<!-- Generated from design/SPEC.src.md; make changes in the source fragments. -->
# ECL Language Specification

## Language overview

ECL is a homoiconic concatenative array language. A program is a sequence of
values evaluated from left to right against an operand stack. Evaluating a word
resolves and invokes its binding; evaluating any other value pushes that value.
Words consume operands from the top of the stack and push their results
there.

A quotation is a list used as a program. Lists are also ECL's general ordered
aggregate, so code and data have the same value representation and can be
built, inspected, and transformed by the same operations. Concatenating two
programs composes their stack transformations. Many scalar operations pervade
lists and dictionaries recursively, giving the same language an array
interpretation.

Values are immutable. Bindings associate names with executable bodies and may
be replaced without mutating either the old body or values that refer to its
name. Word occurrences retain the namespace their names are resolved in. Each word
is resolved in its own namespace when it is reached, so a replacement reaches every
later call, including calls from code defined before it.

A unit is the boundary of failure and operand-stack rollback. Modules register
immutable code images under global names. Tasks execute isolated units under
structured concurrency, and a task's mailbox is the only state outside a unit's
own stack.

## Notation and terminology

In a stack effect `( before -- after )`, the top of the operand stack is at the
right. Names in an effect describe positions and introduce no runtime
variables. 

A **form** is a grammatical source construct. Reading a form produces an ECL
**value**, possibly with semantic metadata. A **word** is an executable value
whose identity is its kind and spelling. A **word occurrence** is a stored word
together with any resolution and provenance metadata assigned to that
occurrence. A **quotation** is a list applied as a program. A **binding**
associates a name with an executable body and metadata. A **namespace** is a
binding map with a fixed parent. An **activation** is one invocation of a
binding. A **module image** is the immutable code and definitions `@defm`
constructs; a **registration** is the named holder, one per module name,
through which an image is published and invoked.

## Source language

### Source text

- Source is UTF-8. Reading invalid UTF-8 raises a `` `parse `` error.
- `#` begins a comment that runs to end of line, outside strings. Shebang
  lines are therefore comments.
- Tokens are separated by whitespace: Unicode whitespace, plus comma —
  `,` is whitespace, so pasted `[1, 2, 3]` reads as `[1 2 3]`.
- `;` is reserved: a parse error outside strings and comments.
- `|` is a reserved delimiter: legal only as the locals markers
  immediately after `(` or `[` (see Forms); anywhere else it is a parse
  error.
- Every token that the reader produces records its provenance (source name,
  line, and column), and error dicts include that provenance when it is
  known.

### Tokens

The token kinds are the six delimiters `( ) [ ] { }`, string literals, and
*atoms*: maximal runs of non-whitespace, non-delimiter, non-reserved
characters. An atom is classified whole-token, in this order:

1. **Number** — the entire token parses as a number, else it is not one
   (`2x` and `1+` are words; `-3` is a number; `-` is a word).
   - int64: optional `+`/`-` sign, then decimal digits with optional `_`
     separators strictly between digits (1_000_000), or `0x` followed by
     hex digits. `_` is not permitted in hex literals. A literal outside
     the int64 range is a parse error.
   - float64: `digits . digits` with an optional exponent (`e`/`E`,
     optional sign), or `digits` followed by an exponent. Digits are
     required on both sides of `.` — `.5` and `5.` therefore lex as words.
     `_` is not permitted in float literals. Decimal values round to the
     nearest float64, with ties to even, including subnormals and signed
     zero on underflow. A literal that overflows float64 is a parse error.
   - The whole tokens `inf`, `+inf`, and `-inf` are float literals (they
     are numbers, so the names leave the word namespace). NaN has no
     literal; NaN values do not exist (see Numbers).
2. **Char** — `\` followed by one character (\a), one of the
   names `\space`, `\tab`, `\newline`, or `\u{...}` with one to six hex
   digits denoting a Unicode scalar value (surrogate halves and values above
   U+10FFFF are parse errors).
3. **Quote** — `` ` `` followed by a symbol. It reads as one quoted occurrence
   of that symbol, which run pushes the symbol: `` `foo `` and `(foo) first`
   push the same value. 
   `` ` `` is reserved token-initially and banned inside symbols.
4. **Slot** — `.x`, `.y`, or `.z`: an implicit local (see Forms).
   Slots are not symbols and cannot be quoted.
5. **Symbol** — anything else. A symbol pushes nothing by itself: when the
   list it occurs in is run, it is resolved by lookup and executed.

**Symbols** are one or more segments joined by `.`. The last `.` in a symbol
separates a module name on the left from the word on the right; module names
can include more dots, which have no additional meaning. 

Symbols with spaces in them can be constructed by wrapping the whole spelling
in single quotes.

**Strings** are constructed with double quotes, and may span newlines. Raw
newlines, indentation, and blank lines inside the quotes are literal; there is
no triple-quoted, dedented, or margin-stripped form. The escapes are `\\`
for backslash, `\"` for double quote, `\n` for newline, `\t` for tab, and
`\u{...}` for a Unicode scalar value given by one to six hex digits. Any other
escape, or a malformed Unicode escape, is a parse error.

### Forms

```ebnf
program  :=  form*
form     :=  list | dict | atom
list     :=  "(" locals? form* ")"  |  "[" locals? form* "]"
dict     :=  "{" (form form)* "}"
locals   :=  "|" name+ "|"           # names: distinct unqualified symbols
```

- `( )` and `[ ]` construct the same kind of value---a list of the
  enclosed forms. Symbols inside of list literals are *never evaluated*;  the
  forms `(foo)`, `` (`foo) ``, `[foo]` and `` [`foo] `` all produce
  values that evaluate as equal: one-element lists containing the symbol `foo`. 
  (Critically, however, the semantics of `apply` on the resulting lists are
  different: unquoting `` (`foo) `` merely pushes the symbol to the stack,
  while unquoting `(foo)` executes the symbol.) 
  The pair choice is free per pair, and **pairs must match**:
  `[1 2 3)` is a parse error. (Printing chooses brackets by
  canonical value shape; see Printing.)
- `{ k v ... }` constructs a dict value. Adjacent top-level forms are paired as
  key and value. As with lists, symbols inside of dict literals are not
  evaluated. An odd form count or a duplicate key is a parse error.
- Locals create temporary, quotation-internal bindings. Any word bound in the
  locals declaration can be used any number of times within the quotation.
  The first name receives the deepest consumed stack value and the last name
  the top value, so `1 2 (|x y| x y -) apply` is `-1`.
  Locals do **not** exhibit lexical scoping: a local is not visible inside a
  nested quotation within the declaring body. 
- Slots are implicit locals. A list whose top-level forms include a slot binds
  as many values as its highest slot's position (`.x` 1, `.y` 2, `.z` 3), and
  each slot pushes its value: `(.x .x *)` is `(|x| x x *)`, and `(.y 1 +)`
  consumes two values and keeps the top one. A slot belongs to the innermost
  list that contains it, so a nested list's slots are its own. A list may not
  have both a locals declaration and slots at its top level.

## Values and external representations

#### Chapter 1

##### Domains

> This model is normative for the closed set of value kinds, immutable scalar and aggregate content, whole-value matching, dictionary key identity, recursive readability, and hash congruence. It abstracts over concrete storage, float encoding, source grammar, printing, pervasion, and the operations that construct or consume values. 

`Value`.

`ValueType`.

##### Rules

> There are nine value kinds.

**value-type** *value*: `Value` ⇒ `ValueType`.

**int-type** ⇒ `ValueType`.

**float-type** ⇒ `ValueType`.

**char-type** ⇒ `ValueType`.

**symbol-type** ⇒ `ValueType`.

**list-type** ⇒ `ValueType`.

**dict-type** ⇒ `ValueType`.

**task-type** ⇒ `ValueType`.

**port-type** ⇒ `ValueType`.

**address-type** ⇒ `ValueType`.

**kind-name** *kind*: `ValueType` ⇒ `String`.

---

> The set of value kinds is closed: every value has one of these nine kinds.

**value-type** *value* = **int-type** ∨ **value-type** *value* = **float-type** ∨ **value-type** *value* = **char-type** ∨ **value-type** *value* = **symbol-type** ∨ **value-type** *value* = **list-type** ∨ **value-type** *value* = **dict-type** ∨ **value-type** *value* = **task-type** ∨ **value-type** *value* = **port-type** ∨ **value-type** *value* = **address-type**.

> `kind-name` is the name `type` reports for a kind. The nine names differ, so the kinds are distinct and the total `value-type` rule assigns exactly one kind to every value.

**kind-name** **int-type** = "int" ∧ **kind-name** **float-type** = "float" ∧ **kind-name** **char-type** = "char" ∧ **kind-name** **symbol-type** = "symbol" ∧ **kind-name** **list-type** = "list" ∧ **kind-name** **dict-type** = "dict" ∧ **kind-name** **task-type** = "task" ∧ **kind-name** **port-type** = "port" ∧ **kind-name** **address-type** = "address".

#### Chapter 2

##### Domains

> Scalar payloads and aggregate contents determine value identity within their respective kinds. Numeric magnitude separately determines mathematical matching across int and float, so distinct float payloads such as positive and negative zero may still match. A list's contents are finite and ordered. A dictionary is a finite sequence of entries, each a key and a value, and two keys are the same key exactly when they match as whole values. The order of the entries is part of the dictionary's value. 

`NumericMagnitude`.

`FloatPayload`.

##### Rules

**int-payload** *value*: `Value`, **value-type** *value* = **int-type** ⇒ `Int`.

**float-payload** *value*: `Value`, **value-type** *value* = **float-type** ⇒ `FloatPayload`.

**char-codepoint** *value*: `Value`, **value-type** *value* = **char-type** ⇒ `Nat0`.

**symbol-spelling** *value*: `Value`, **value-type** *value* = **symbol-type** ⇒ `String`.

**list-length** *value*: `Value`, **value-type** *value* = **list-type** ⇒ `Nat0`.

**list-element** *value*: `Value`, *index*: `Nat`, **value-type** *value* = **list-type**, *index* ≤ **list-length** *value* ⇒ `Value`.

**address-mailbox** *value*: `Value`, **value-type** *value* = **address-type** ⇒ `Value`.

**dict-size** *dictionary*: `Value`, **value-type** *dictionary* = **dict-type** ⇒ `Nat0`.

**dict-key** *dictionary*: `Value`, *index*: `Nat`, **value-type** *dictionary* = **dict-type**, *index* ≤ **dict-size** *dictionary* ⇒ `Value`.

**dict-value** *dictionary*: `Value`, *index*: `Nat`, **value-type** *dictionary* = **dict-type**, *index* ≤ **dict-size** *dictionary* ⇒ `Value`.

**dict-has-key?** *dictionary*: `Value`, *key*: `Value`, **value-type** *dictionary* = **dict-type** ⇒ `Bool`.

**dict-value-for-key** *dictionary*: `Value`, *key*: `Value`, **value-type** *dictionary* = **dict-type**, **dict-has-key?** *dictionary* *key* ⇒ `Value`.

**numeric-value?** *value*: `Value` ⇒ `Bool`.

**numeric-magnitude** *value*: `Value`, **numeric-value?** *value* ⇒ `NumericMagnitude`.

**boolean-value?** *value*: `Value` ⇒ `Bool`.

**string-value?** *value*: `Value` ⇒ `Bool`.

**readable?** *value*: `Value` ⇒ `Bool`.

**value-hash** *value*: `Value` ⇒ `Int`.

---

> Numbers are exactly the int and float values.

**numeric-value?** *value* ↔ **value-type** *value* = **int-type** ∨ **value-type** *value* = **float-type**.

> An int's payload is a signed 64-bit integer.

**int-payload** *value* ≥ 0 - 2147483648 · 4294967296 ∧ **int-payload** *value* ≤ 2147483648 · 4294967296 - 1.

> A char's payload is one Unicode scalar value.

**char-codepoint** *value* ≤ 1114111 ∧ ¬(**char-codepoint** *value* ≥ 55296 ∧ **char-codepoint** *value* ≤ 57343).

> Scalar payloads determine value identity within each scalar kind.

**int-payload** *left* = **int-payload** *right* → *left* = *right*.

**float-payload** *left* = **float-payload** *right* → *left* = *right*.

**char-codepoint** *left* = **char-codepoint** *right* → *left* = *right*.

**symbol-spelling** *left* = **symbol-spelling** *right* → *left* = *right*.

> A list is a finite ordered sequence. Its length and positional elements determine its value identity.

**list-length** *left* = **list-length** *right* ∧ (∀ *index*: `Nat`, *index* ≤ **list-length** *left* · **list-element** *left* *index* = **list-element** *right* *index*) → *left* = *right*.

> Booleans are exactly the int values 0 and 1.

**boolean-value?** *value* → **value-type** *value* = **int-type**.

**value-type** *value* = **int-type** → (**boolean-value?** *value* ↔ **int-payload** *value* = 0 ∨ **int-payload** *value* = 1).

> A string is exactly a list whose elements are all chars. The empty list is therefore both a string and any other role compatible with empty list data.

**string-value?** *value* ↔ **value-type** *value* = **list-type** ∧ (∀ *index*: `Nat`, *index* ≤ **list-length** *value* · **value-type** (**list-element** *value* *index*) = **char-type**).

> Whole-value matching is reflexive.

**matches?** *value* *value*.

> Whole-value matching is symmetric.

**matches?** *left* *right* → **matches?** *right* *left*.

> Whole-value matching is transitive.

∀ *first*: `Value`, *second*: `Value`, *third*: `Value`, **matches?** *first* *second*, **matches?** *second* *third* · **matches?** *first* *third*.

> Values match only as numbers across the two numeric kinds, or within the same non-numeric kind.

**matches?** *left* *right* → **numeric-value?** *left* ∧ **numeric-value?** *right* ∨ **value-type** *left* = **char-type** ∧ **value-type** *right* = **char-type** ∨ **value-type** *left* = **symbol-type** ∧ **value-type** *right* = **symbol-type** ∨ **value-type** *left* = **list-type** ∧ **value-type** *right* = **list-type** ∨ **value-type** *left* = **dict-type** ∧ **value-type** *right* = **dict-type** ∨ **value-type** *left* = **task-type** ∧ **value-type** *right* = **task-type** ∨ **value-type** *left* = **port-type** ∧ **value-type** *right* = **port-type** ∨ **value-type** *left* = **address-type** ∧ **value-type** *right* = **address-type**.

> Numeric matching is exact mathematical-value equality across int and float.

**numeric-value?** *left* ∧ **numeric-value?** *right* → (**matches?** *left* *right* ↔ **numeric-magnitude** *left* = **numeric-magnitude** *right*).

> Equal int magnitudes are exactly equal int payloads.

**value-type** *left* = **int-type** ∧ **value-type** *right* = **int-type** → (**numeric-magnitude** *left* = **numeric-magnitude** *right* ↔ **int-payload** *left* = **int-payload** *right*).

> Chars and symbols match exactly when their scalar contents match.

**value-type** *left* = **char-type** ∧ **value-type** *right* = **char-type** → (**matches?** *left* *right* ↔ **char-codepoint** *left* = **char-codepoint** *right*).

**value-type** *left* = **symbol-type** ∧ **value-type** *right* = **symbol-type** → (**matches?** *left* *right* ↔ **symbol-spelling** *left* = **symbol-spelling** *right*).

> Lists match recursively and positionally.

**value-type** *left* = **list-type** ∧ **value-type** *right* = **list-type** → (**matches?** *left* *right* ↔ **list-length** *left* = **list-length** *right* ∧ (∀ *index*: `Nat`, *index* ≤ **list-length** *left* · **matches?** (**list-element** *left* *index*) (**list-element** *right* *index*))).

> Whole-value matching is dictionary-key identity: no two entries of one dictionary have matching keys, a dictionary has a key exactly when one of its entries has a matching key, and the value for that key is that entry's value.

∀ *dictionary*: `Value`, *first*: `Nat`, *second*: `Nat`, **value-type** *dictionary* = **dict-type**, *first* ≤ **dict-size** *dictionary*, *second* ≤ **dict-size** *dictionary*, *first* ≠ *second* · ¬**matches?** (**dict-key** *dictionary* *first*) (**dict-key** *dictionary* *second*).

∀ *dictionary*: `Value`, *key*: `Value`, **value-type** *dictionary* = **dict-type** · **dict-has-key?** *dictionary* *key* ↔ (∃ *index*: `Nat`, *index* ≤ **dict-size** *dictionary* · **matches?** (**dict-key** *dictionary* *index*) *key*).

∀ *dictionary*: `Value`, *index*: `Nat`, *key*: `Value`, **value-type** *dictionary* = **dict-type**, *index* ≤ **dict-size** *dictionary*, **dict-has-key?** *dictionary* *key*, **matches?** (**dict-key** *dictionary* *index*) *key* · **dict-value-for-key** *dictionary* *key* = **dict-value** *dictionary* *index*.

> Dictionaries match positionally: they have the same number of entries, and the keys and the values at each position match.

**value-type** *left* = **dict-type** ∧ **value-type** *right* = **dict-type** → (**matches?** *left* *right* ↔ **dict-size** *left* = **dict-size** *right* ∧ (∀ *index*: `Nat`, *index* ≤ **dict-size** *left* · **matches?** (**dict-key** *left* *index*) (**dict-key** *right* *index*) ∧ **matches?** (**dict-value** *left* *index*) (**dict-value** *right* *index*))).

> A task value only matches itself.

**value-type** *left* = **task-type** ∧ **value-type** *right* = **task-type** → (**matches?** *left* *right* ↔ *left* = *right*).

> A port value only matches itself.

**value-type** *left* = **port-type** ∧ **value-type** *right* = **port-type** → (**matches?** *left* *right* ↔ *left* = *right*).

> An address denotes the mailbox of one task capability.

**value-type** (**address-mailbox** *value*) = **task-type**.

> Address values match when they correspond to the same task.

**value-type** *left* = **address-type** ∧ **value-type** *right* = **address-type** → (**matches?** *left* *right* ↔ **address-mailbox** *left* = **address-mailbox** *right*).

> Scalar source kinds have readable representations.

**value-type** *value* = **int-type** ∨ **value-type** *value* = **float-type** ∨ **value-type** *value* = **char-type** ∨ **value-type** *value* = **symbol-type** → **readable?** *value*.

> Task, port, and address values have diagnostic displays but no readable representations.

**value-type** *value* = **task-type** ∨ **value-type** *value* = **port-type** ∨ **value-type** *value* = **address-type** → ¬**readable?** *value*.

> A list is readable exactly when all its elements are readable.

**value-type** *value* = **list-type** → (**readable?** *value* ↔ (∀ *index*: `Nat`, *index* ≤ **list-length** *value* · **readable?** (**list-element** *value* *index*))).

> A dictionary is readable exactly when all its keys and values are readable.

**value-type** *value* = **dict-type** → (**readable?** *value* ↔ (∀ *index*: `Nat`, *index* ≤ **dict-size** *value* · **readable?** (**dict-key** *value* *index*) ∧ **readable?** (**dict-value** *value* *index*))).

> Hashing is congruent with whole-value matching.

**matches?** *left*
*right* → **value-hash** *left* = **value-hash** *right*.

#### Chapter 3

##### Rules

> `matches?` is the equivalence exposed by `match?` and used for dictionary-key identity. Lists match recursively by position. Dictionaries match by their entries, in order. Task and port values match only themselves. Resolution context, source spans, provenance, and storage identity are absent from these rules and therefore cannot affect matching or hashing.

**matches?** *left*: `Value`, *right*: `Value` ⇒ `Bool`.



### Representation 

Float values use IEEE 754 binary64, excluding NaN; `inf` and `-inf` are
ordinary values. Integer overflow is an error, never wrapping or promotion.
See Numbers.

Symbol quotedness is execution metadata on a symbol value; quoted and unquoted
symbols are the same kind.

A quotation, vector, or matrix row are all represented with a list. While the
interpreter may specialize implementation and operations over homogeneous typed
lists, printing uses canonical value shape rather than storage specialization
(see Readable representations and display). Lists don't have any rank or axis
metadata.

A task is an opaque capability bound to its session and prints as `<task:N>`. A
port is an opaque capability for a host endpoint and prints as `<port:N>`. Task
and port displays are rejected by the reader. Port identity is observable only
through ordinary whole-value matching and hashing; no conforming operation may
recover an operating-system descriptor, process identifier, or implementation
pointer from one.

### Readable representations and display

A **diagnostic display** is human-facing text without a read-back guarantee.
An operation may produce display text for every value, but any print/read
guarantee applies only to the formally defined readable subset. Reader
provenance, resolution metadata, and source spans need not be reproduced by
that round trip.

Printing never exposes storage specialization. A non-string list uses `[...]`
when its value has canonical array shape—a homogeneous flat vector of numbers
or chars, or a rectangular nesting of such vectors—and `(...)` otherwise. A
vector of symbols has a quotation's shape and prints with `(...)` however it
was built, and a quoted occurrence prints as its quote, so `` (`x) `` prints as
`` (`x) ``. Both delimiters read as the same list kind. Thus `(1 2 3)` prints
as `[1 2 3]`, `[dup swap]` prints as `(dup swap)`, and the ragged result of
`[[1 2] [3]] 10 *` prints as `([10 20] [30])`. Strings use quoted string
syntax.

### Equality and ordering

`match?` exposes the model's whole-value equivalence. Numeric magnitude maps
binary64 values to their exact mathematical values: `2` matches `2.0`, and
`0.0` matches `-0.0`; a mixed comparison does not first round an integer to
binary64. Matching specifies structural data equivalence, so two matching
quotations may nevertheless behave differently when applied.

`=` is instead pervasive equality: it descends aggregate structure and
produces a scalar boolean or boolean mask (see Pervasion). For example,
`[1 2] [1 2] =` is `[1 1]`, while `[1 2] [1 2] match?` is `1`.

- `cmp` is a three-way total ordering (−1/0/1) on numbers, chars (by
  codepoint), and lists, which order lexicographically by their elements' `cmp`
  and then by length; strings are lists of chars. Any other operands,
  including a pair of different kinds, raise a `` `type `` error. However, two
  lists compare only through their first unequal element pair, so the elements
  after that pair are never compared. `grade` and `grade-down` order by this
  ordering. Both are stable, so elements that compare equal keep their
  original order.
- A dictionary's entries have an order, and that order is part of the value.
  Two dictionaries match only when they have the same keys in the same order
  and the values under each key match, so `{a 1 b 2}` does not match
  `{b 2 a 1}`. Every enumeration (`dict.keys`, `dict.vals`, `dict.pairs`,
  `each`, printing) visits the entries in that order. The entries of a literal
  or of a dictionary built from lists (`dict.zip`, `dict.from-pairs`) are in
  source or list order. An operation on an existing dictionary keeps the order
  of the entries it retains: `put` replaces a value in place and adds a new
  key at the end, and a merge, including pervasive arithmetic over two
  dictionaries, keeps the left operand's entries and then adds the right
  operand's new keys in their order. `group` adds each distinct element in
  order of its first occurrence. `dict.take` is the exception: it returns the
  selected entries in the order of its key list, so a key list reorders a
  dictionary the way an index list reorders a list through `at`.
- `grade` and `grade-down` over a dictionary return its keys, in the order of
  their values. Keys whose values compare equal keep their entry order. For
  example, `"cabacadcbe" group (len) each grade-down 3 take` is `"cab"`, and
  `{a 3 b 1 c 2} dup grade dict.take` is `{b 1 c 2 a 3}`.
- Words that require a boolean reject every value outside the formally defined
  Boolean role, including other ints.

## Core evaluation

Evaluation processes a program sequence from left to right. Evaluating a word
occurrence resolves and invokes it. Evaluating any other value appends that
value to the operand stack. Applying a quotation evaluates the quotation's
values as a program; a quotation containing no words therefore pushes its
elements in order.

Ordinary word evaluation is one observable operation:

1. Resolve the occurrence to its current definition.
2. Establish the definition's activation context.
3. Evaluate the definition's executable body.

Resolution does not produce a binding or callable value on the operand stack.
Bindings are not first-class, and ordinary word reference always invokes.
Reflection operations inspect binding metadata through separate mechanisms.

### Resolution

Every word is resolved when it is reached, in the namespace that occurrence was
written in (see [Where a word resolves](#where-a-word-resolves)), against the current definitions and module
registrations. This holds alike for top-level source, for definition bodies,
and for every quotation applied at run time, by `apply`, a combinator,
`@attempt`, or as a task's body. Nothing is checked before it is reached: an
unresolved word fails with `` `undefined-word `` at that word, after the forms
before it have run, and a word that is never reached never fails. Nested
quotations and quoted words are data and resolve only when they are themselves
applied.

### Definition 

Definitions are introduced with the word `def`. Publishing a definition checks
nothing about the words of its body: the body resolves each word whenever it
runs. A body may therefore call itself, refer to a word defined later, and
recurse mutually with another definition, and a word that resolves to nothing
fails where it is reached, never where it is defined.

A definition written to the session is published as `def` runs.

A definition written in a module's construction body is staged by the body and
published when the module is registered. A staged definition is not visible to
any lookup before then.

A body running when a word it calls is replaced may run the old definition for
earlier calls and the new one for later ones. There is no historical view: a
unit, a task, and an `@attempt` each use the definitions that are current when
each word is reached. Explicit operations on names — `execute`, `doc`, `effect`, and
`see` — resolve the supplied symbol in its own namespace against the current
definitions each time they run. 

A word written in a module resolves in the module as registered when the word
is reached, as a qualified name does. Re-registering a module therefore reaches
code of the module that is already running and quotations that escaped it, and
a word that the new registration no longer defines resolves in core, or
raises `` `undefined-word `` where it is reached.

A reader-produced aggregate may separately retain **source spans**, which
record where the aggregate and its reader-built descendants were read. Spans
support diagnostics and reflection. They are not an AST, a captured
environment, or a resolution namespace for a whole quotation. Runtime aggregate
reconstruction does not acquire spans. Resolution context, spans, and
provenance are semantic metadata on stored occurrences and aggregates, but
none is part of value identity.

### Errors

Errors are crash-only. There is no try/catch or handler quotation: an error
propagates outward through every unit it reaches until a boundary that
constructs a value from the error. Units nest strictly inside the task or root
that opened them, so a unit cannot end while a unit nested in it is still
running. `raise` initiates that propagation from an error value, and `fail` is
sugar for raising an error whose kind is `` `user `` and whose message is the
supplied string.

A program receives a failure as data only outside an explicit boundary: `@attempt`, or
the concurrent `@spawn`/`task.await` path, returns `{ok (values)}` after
success or `{err error}` after failure. Each envelope is an ordinary dictionary
and is the boundary's only result value. The REPL is the implicit top-level
boundary; a script's boundary is the process. Cancellation propagates the same
way but no boundary inside the cancelled task reifies a cancellation error, so
cancelling a task or the root fails every unit it has open, innermost first.

Source-position and other diagnostic fields appear when known. Absence is
represented by an absent field, never by a nil value. Runtime-assembled code
has no source position by construction, and no host exception or host stack
frame is exposed as ECL error data.

An error built from a failure records where it happened. `'data` contains
`'source`, `'line`, and `'col` for the failure's position, and `'sites`, a
list parallel to `'trace` giving each entry's call site as a dictionary of
the same three fields, empty where no position is known. A word whose body
was marked with `helper` is a helper: a failure inside it is positioned at
the call that entered it, and that applies outward through every enclosing
helper, so an assertion reports the code that asserted rather than its own
body. `assert` and `fail` are helpers. A tail call does not keep its caller
in the trace; a word tail-called from a helper's body takes that helper's
call site. A raised dictionary keeps whichever of these fields it already
has.

**Imports:** ECL_VALUES

#### Chapter 1

##### Rules

> ECL errors are ordinary values with the dictionary kind. An error has a required symbol at `'kind`. The other schema fields are optional, and each has a fixed type when it is present: `'msg` is a string, `'word` is a symbol, `'trace` is a list of symbols, and `'data` is a dictionary. Other diagnostic and kind-specific fields are permitted. The predicates here classify immutable values independently of execution state.

**error-value?** *value*: `Value` ⇒ `Bool`.

**kind-field-valid?** *value*: `Value` ⇒ `Bool`.

**message-field-valid?** *value*: `Value` ⇒ `Bool`.

**word-field-valid?** *value*: `Value` ⇒ `Bool`.

**trace-field-valid?** *value*: `Value` ⇒ `Bool`.

**data-field-valid?** *value*: `Value` ⇒ `Bool`.

**symbol-list-value?** *value*: `Value` ⇒ `Bool`.

**kind-field** ⇒ `Value`.

**message-field** ⇒ `Value`.

**word-field** ⇒ `Value`.

**trace-field** ⇒ `Value`.

**data-field** ⇒ `Value`.

---

> The five schema keys are symbols with these exact spellings.

**value-type** **kind-field** = **symbol-type** ∧ **symbol-spelling** **kind-field** = "kind" ∧ **value-type** **message-field** = **symbol-type** ∧ **symbol-spelling** **message-field** = "msg" ∧ **value-type** **word-field** = **symbol-type** ∧ **symbol-spelling** **word-field** = "word" ∧ **value-type** **trace-field** = **symbol-type** ∧ **symbol-spelling** **trace-field** = "trace" ∧ **value-type** **data-field** = **symbol-type** ∧ **symbol-spelling** **data-field** = "data".

> A trace is a list containing only symbols. The empty list is a valid trace.

**symbol-list-value?** *value* ↔ **value-type** *value* = **list-type** ∧ (∀ *index*: `Nat`, *index* ≤ **list-length** *value* · **value-type** (**list-element** *value* *index*) = **symbol-type**).

> Non-dictionaries cannot satisfy any error-schema field predicate.

**value-type** *value* ≠ **dict-type** → ¬**kind-field-valid?** *value* ∧ ¬**message-field-valid?** *value* ∧ ¬**word-field-valid?** *value* ∧ ¬**trace-field-valid?** *value* ∧ ¬**data-field-valid?** *value*.

> The `'kind` field is required and its value is a symbol.

¬**dict-has-key?** *value* **kind-field** → ¬**kind-field-valid?** *value*.

**value-type** *value* = **dict-type** ∧ **dict-has-key?** *value* **kind-field** → (**kind-field-valid?** *value* ↔ **value-type** (**dict-value-for-key** *value* **kind-field**) = **symbol-type**).

> The `'msg` field is optional and, when present, is a string.

¬**dict-has-key?** *value* **message-field** → **message-field-valid?** *value*.

**value-type** *value* = **dict-type** ∧ **dict-has-key?** *value* **message-field** → (**message-field-valid?** *value* ↔ **string-value?** (**dict-value-for-key** *value* **message-field**)).

> The `'word` field is optional and, when present, is a symbol.

¬**dict-has-key?** *value* **word-field** → **word-field-valid?** *value*.

**value-type** *value* = **dict-type** ∧ **dict-has-key?** *value* **word-field** → (**word-field-valid?** *value* ↔ **value-type** (**dict-value-for-key** *value* **word-field**) = **symbol-type**).

> The `'trace` field is optional and, when present, is a list of symbols.

¬**dict-has-key?** *value* **trace-field** → **trace-field-valid?** *value*.

**value-type** *value* = **dict-type** ∧ **dict-has-key?** *value* **trace-field** → (**trace-field-valid?** *value* ↔ **symbol-list-value?** (**dict-value-for-key** *value* **trace-field**)).

> The `'data` field is optional and, when present, is a dictionary.

¬**dict-has-key?** *value* **data-field** → **data-field-valid?** *value*.

**value-type** *value* = **dict-type** ∧ **dict-has-key?** *value* **data-field** → (**data-field-valid?** *value* ↔ **value-type** (**dict-value-for-key** *value* **data-field**) = **dict-type**).

> A value is an error exactly when it is a dictionary satisfying every field rule above. Fields outside this schema do not affect validity.

**error-value?** *value* ↔ **value-type** *value* = **dict-type** ∧ **kind-field-valid?** *value* ∧ **message-field-valid?** *value* ∧ **word-field-valid?** *value* ∧ **trace-field-valid?** *value* ∧ **data-field-valid?** *value*.

#### Chapter 2

##### Rules

> The core error-kind taxonomy is closed. Every other symbol remains available as a user-defined error kind, so a symbol that this predicate rejects is still valid in an error's `'kind` field.

**core-error-kind?** *value*: `Value` ⇒ `Bool`.

**underflow-error-kind** ⇒ `Value`.

**undefined-word-error-kind** ⇒ `Value`.

**type-error-kind** ⇒ `Value`.

**shape-error-kind** ⇒ `Value`.

**conform-error-kind** ⇒ `Value`.

**overflow-error-kind** ⇒ `Value`.

**domain-error-kind** ⇒ `Value`.

**contract-error-kind** ⇒ `Value`.

**parse-error-kind** ⇒ `Value`.

**io-error-kind** ⇒ `Value`.

**cancelled-error-kind** ⇒ `Value`.

**timeout-error-kind** ⇒ `Value`.

**user-error-kind** ⇒ `Value`.

---

> Each core error kind is the symbol with the corresponding source spelling.

**value-type** **underflow-error-kind** = **symbol-type** ∧ **symbol-spelling** **underflow-error-kind** = "underflow" ∧ **value-type** **undefined-word-error-kind** = **symbol-type** ∧ **symbol-spelling** **undefined-word-error-kind** = "undefined-word" ∧ **value-type** **type-error-kind** = **symbol-type** ∧ **symbol-spelling** **type-error-kind** = "type" ∧ **value-type** **shape-error-kind** = **symbol-type** ∧ **symbol-spelling** **shape-error-kind** = "shape" ∧ **value-type** **conform-error-kind** = **symbol-type** ∧ **symbol-spelling** **conform-error-kind** = "conform" ∧ **value-type** **overflow-error-kind** = **symbol-type** ∧ **symbol-spelling** **overflow-error-kind** = "overflow" ∧ **value-type** **domain-error-kind** = **symbol-type** ∧ **symbol-spelling** **domain-error-kind** = "domain" ∧ **value-type** **contract-error-kind** = **symbol-type** ∧ **symbol-spelling** **contract-error-kind** = "contract" ∧ **value-type** **parse-error-kind** = **symbol-type** ∧ **symbol-spelling** **parse-error-kind** = "parse" ∧ **value-type** **io-error-kind** = **symbol-type** ∧ **symbol-spelling** **io-error-kind** = "io" ∧ **value-type** **cancelled-error-kind** = **symbol-type** ∧ **symbol-spelling** **cancelled-error-kind** = "cancelled" ∧ **value-type** **timeout-error-kind** = **symbol-type** ∧ **symbol-spelling** **timeout-error-kind** = "timeout" ∧ **value-type** **user-error-kind** = **symbol-type** ∧ **symbol-spelling** **user-error-kind** = "user".

> No other value is a core error kind.

**core-error-kind?** *value* ↔ *value* = **underflow-error-kind** ∨ *value* = **undefined-word-error-kind** ∨ *value* = **type-error-kind** ∨ *value* = **shape-error-kind** ∨ *value* = **conform-error-kind** ∨ *value* = **overflow-error-kind** ∨ *value* = **domain-error-kind** ∨ *value* = **contract-error-kind** ∨ *value* = **parse-error-kind** ∨ *value* = **io-error-kind** ∨ *value* = **cancelled-error-kind** ∨ *value* = **timeout-error-kind** ∨ *value* = **user-error-kind**.

#### Chapter 3

##### Rules

> Results are ordinary values with the dictionary kind. A successful result has exactly one `'ok` entry, which contains the ordered values left on the successful unit's stack. A failed result has exactly one `'err` entry, which contains an error value. No value has both forms.

**result-value?** *value*: `Value` ⇒ `Bool`.

**successful-result-value?** *value*: `Value` ⇒ `Bool`.

**failed-result-value?** *value*: `Value` ⇒ `Bool`.

**successful-result-values** *value*: `Value` ⇒ `Value`.

**failed-result-error** *value*: `Value` ⇒ `Value`.

**ok-field** ⇒ `Value`.

**err-field** ⇒ `Value`.

---

> Result tags are symbols with the source spellings `ok` and `err`.

**value-type** **ok-field** = **symbol-type** ∧ **symbol-spelling** **ok-field** = "ok" ∧ **value-type** **err-field** = **symbol-type** ∧ **symbol-spelling** **err-field** = "err".

> A successful result is exactly a one-entry dictionary tagged `'ok` whose payload is a list of successful stack values.

**successful-result-value?** *value* → **value-type** *value* = **dict-type**.

**value-type** *value* = **dict-type** ∧ **successful-result-value?** *value* → **dict-has-key?** *value* **ok-field**.

**value-type** *value* = **dict-type** ∧ **dict-has-key?** *value* **ok-field** → (**successful-result-value?** *value* ↔ (∀ *key*: `Value`, **dict-has-key?** *value* *key* · **matches?** *key* **ok-field**) ∧ **value-type** (**dict-value-for-key** *value* **ok-field**) = **list-type**).

> A failed result is exactly a one-entry dictionary tagged `'err` whose payload satisfies the error schema.

**failed-result-value?** *value* → **value-type** *value* = **dict-type**.

**value-type** *value* = **dict-type** ∧ **failed-result-value?** *value* → **dict-has-key?** *value* **err-field**.

**value-type** *value* = **dict-type** ∧ **dict-has-key?** *value* **err-field** → (**failed-result-value?** *value* ↔ (∀ *key*: `Value`, **dict-has-key?** *value* *key* · **matches?** *key* **err-field**) ∧ **error-value?** (**dict-value-for-key** *value* **err-field**)).

> The payload accessors expose the successful values list or failed error after the corresponding result form has been established.

**successful-result-value?** *value* → **successful-result-values** *value* = **dict-value-for-key** *value* **ok-field**.

**failed-result-value?** *value* → **failed-result-error** *value* = **dict-value-for-key** *value* **err-field**.

> Results are exactly the successful and failed forms.

**result-value?** *value* ↔ **successful-result-value?** *value* ∨ **failed-result-value?** *value*.

> The two result forms are disjoint.

**successful-result-value?** *value* → ¬**failed-result-value?** *value*.

#### Chapter 4

##### Rules

> Cancellation and timeout errors are classified by their required `'kind` field. They retain the ordinary error schema, including any optional or kind-specific diagnostic fields. Their result forms are ordinary failed result envelopes. A timeout result reports only that a wait ended, and it is not the target task's terminal result.

**cancelled-error?** *value*: `Value` ⇒ `Bool`.

**timeout-error?** *value*: `Value` ⇒ `Bool`.

**cancelled-result?** *value*: `Value` ⇒ `Bool`.

**timeout-result?** *value*: `Value` ⇒ `Bool`.

---

> Cancellation and timeout errors are exactly the errors of the corresponding core kind.

**cancelled-error?** *value* → **error-value?** *value*.

**error-value?** *value* → (**cancelled-error?** *value* ↔ **dict-value-for-key** *value* **kind-field** = **cancelled-error-kind**).

**timeout-error?** *value* → **error-value?** *value*.

**error-value?** *value* → (**timeout-error?** *value* ↔ **dict-value-for-key** *value*
**kind-field** = **timeout-error-kind**).

> Cancellation and timeout results contain errors of the corresponding kind.

**cancelled-result?** *value* ↔ **failed-result-value?** *value* ∧ **cancelled-error?** (**failed-result-error** *value*).

**timeout-result?** *value* ↔ **failed-result-value?** *value* ∧ **timeout-error?** (**failed-result-error** *value*).



### Units and the transactional stack

Ordinary evaluation may consume operands and perform effects before it fails;
its failure outcome therefore includes the partial operand stack and the
surviving execution state at the point of failure.

**Imports:** ECL_ERRORS

##### Contexts

**`Units`**, **`Nesting`**

#### Chapter 1

##### Action

> This model is normative for the lifecycle of a general ECL unit: successful completion with an ordered result stack, failure with an error, and the strict nesting of units opened inside another.  It deliberately abstracts over evaluation steps, name resolution, concrete values and error dictionaries, environment writes, I/O, randomness, and all other non-stack effects. The surrounding language specification governs those subjects and requires that unit failure does not roll back effects already performed. The model also omits the code a unit runs, the stack it begins on, launch and observation policy, task identity, task trees, scheduling, awaiting, deadlines, cancellation causes, and reclamation. In particular, cancellation reaches this model only as an evaluator-supplied failure error, while a waiting operation's timeout does not alter the target unit.  `@attempt` begins a unit, waits synchronously for one terminal transition, and reifies that outcome. `@spawn` begins the same kind of unit and returns a task capability immediately; `task.await` later reifies the attached unit's terminal outcome through the same mapping. The two therefore agree on result envelope and failure mapping. They differ in ownership: `@spawn` creates a task, which owns the tasks spawned inside it, while `@attempt` is a stack transaction that owns nothing, so tasks spawned inside it belong to the enclosing task or the session root. Task lifetime, ownership, and waiting behavior are governed by the concurrency model.  `Begin unit` starts a unit with no parent. Submissions and unit constructors differ in how they expose the eventual outcome, but those policies do not change how a unit executes. A unit that running code opens inside another unit, such as `@attempt`, `@load`, and module construction, begins through `Begin nested unit`.

**`Units`** ↝ Begin unit.

---

> Beginning a unit selects one identity that has never begun and makes it active.

∃ *unit*: `Unit`, ¬**unit-active?** *unit*, ¬**unit-succeeded?** *unit*, ¬**unit-failed?** *unit* · **unit-active?**′ *unit* ∧ ¬**unit-succeeded?**′ *unit* ∧ ¬**unit-failed?**′ *unit* ∧ (∀ *other*: `Unit`, *other* ≠ *unit* · **unit-active?**′ *other* = **unit-active?** *other* ∧ **unit-succeeded?**′ *other* = **unit-succeeded?** *other* ∧ **unit-failed?**′ *other* = **unit-failed?** *other* ∧ **unit-stack**′ *other* = **unit-stack** *other* ∧ **unit-error**′ *other* = **unit-error** *other*).

#### Chapter 2

##### Domains

> A unit that has begun is in exactly one phase: active, successfully completed, or failed. One in no phase has not begun. `unit-stack` is the evaluator-supplied result of a successful unit and `unit-error` the error of a failed one. Intermediate evaluator stacks are outside the abstraction.

`Unit`.

##### Rules

{**`Units`**} **unit-active?** *unit*: `Unit` ⇒ `Bool`.

{**`Units`**} **unit-succeeded?** *unit*: `Unit` ⇒ `Bool`.

{**`Units`**} **unit-failed?** *unit*: `Unit` ⇒ `Bool`.

{**`Units`**} **unit-stack** *unit*: `Unit`, **unit-succeeded?** *unit* ⇒ `Value`.

{**`Units`**} **unit-error** *unit*: `Unit`, **unit-failed?** *unit* ⇒ `Value`.

> Nesting is fixed when a unit begins. A unit without a parent belongs to a submission or to a task. Its failure is reported to the Session or returned through `task.await`, and it is never reported to another unit.

{**`Nesting`**} **unit-nested?** *unit*: `Unit` ⇒ `Bool`.

{**`Nesting`**} **unit-parent** *unit*: `Unit` ⇒ `Unit`.

{**`Nesting`**} **unit-reifying?** *unit*: `Unit` ⇒ `Bool`.

---

> A unit is in at most one phase.

**unit-active?** *unit* → ¬**unit-succeeded?** *unit* ∧ ¬**unit-failed?** *unit*.

**unit-succeeded?** *unit* → ¬**unit-failed?** *unit*.

> A successfully completed unit exposes a list: its result stack.

**unit-succeeded?** *unit* → **value-type** (**unit-stack** *unit*) = **list-type**.

> A failed unit holds an error value and exposes no stack.

**unit-failed?** *unit* → **error-value?** (**unit-error** *unit*).

> Only a unit that has begun is nested, inside another unit that has begun.

**unit-nested?** *unit* → (**unit-active?** *unit* ∨ **unit-succeeded?** *unit* ∨ **unit-failed?** *unit*) ∧ (**unit-active?** (**unit-parent** *unit*) ∨ **unit-succeeded?** (**unit-parent** *unit*) ∨ **unit-failed?** (**unit-parent** *unit*)) ∧ **unit-parent** *unit* ≠ *unit*.

> Units nest strictly: the parent of an active nested unit is active.

**unit-active?** *unit* ∧ **unit-nested?** *unit* → **unit-active?** (**unit-parent** *unit*).

> A parent succeeds only if every failure nested in it was reified and was not a cancellation.

**unit-nested?** *unit* ∧ **unit-failed?** *unit* ∧ **unit-succeeded?** (**unit-parent** *unit*) → **unit-reifying?** *unit* ∧ ¬**cancelled-error?** (**unit-error** *unit*).

> Initially no unit has begun or is nested.

initially ∀ *candidate*: `Unit` · ¬**unit-active?** *candidate* ∧ ¬**unit-succeeded?** *candidate* ∧ ¬**unit-failed?** *candidate* ∧ ¬**unit-nested?** *candidate*.

#### Chapter 3

##### Action

> `Complete unit successfully` accepts the result produced by the omitted evaluator, makes the active unit terminal, and retains that result as the unit's result stack. The evaluator supplies the result, and the ECL operation that launched the unit does not choose it.

**`Units`** ↝ Complete unit successfully *unit*: `Unit`, *result*: `Value`, **unit-active?** *unit*, **value-type** *result* = **list-type**, (∀ *child*: `Unit`, **unit-nested?** *child*, **unit-parent** *child* = *unit* · ¬**unit-active?** *child*), (∀ *child*: `Unit`, **unit-nested?** *child*, **unit-parent** *child* = *unit*, **unit-failed?** *child* · **unit-reifying?** *child* ∧ ¬**cancelled-error?** (**unit-error** *child*)).

---

> Successful completion makes the unit terminal and exposes the evaluator's complete result stack.

¬**unit-active?**′ *unit*.

**unit-succeeded?**′ *unit*.

¬**unit-failed?**′ *unit*.

**unit-stack**′ *unit* = *result*.

∀ *other*: `Unit`, *other* ≠ *unit* · **unit-active?**′ *other* = **unit-active?** *other* ∧ **unit-succeeded?**′ *other* = **unit-succeeded?** *other* ∧ **unit-failed?**′ *other* = **unit-failed?** *other* ∧ **unit-stack**′ *other* = **unit-stack** *other* ∧ **unit-error**′ *other* = **unit-error** *other*.

#### Chapter 4

##### Action

> `Complete unit with failure` accepts the error produced by the evaluator or by a facility such as concurrency cancellation. Errors are ordinary ECL values satisfying the imported `error-value?` schema. Completion makes the active unit terminal and records the error value. The evaluator's partial stack is neither retained nor exposed. Every error kind follows this same unit transition. Causes and concrete error data are outside the model.

**`Units`** ↝ Complete unit with failure *unit*: `Unit`, *error*: `Value`, **unit-active?** *unit*, **error-value?** *error*, (∀ *child*: `Unit`, **unit-nested?** *child*, **unit-parent** *child* = *unit* · ¬**unit-active?** *child*).

---

> Failure makes the unit terminal and records the evaluator-supplied error.

¬**unit-active?**′ *unit*.

¬**unit-succeeded?**′ *unit*.

**unit-failed?**′ *unit*.

**unit-error**′ *unit* = *error*.

∀ *other*: `Unit`, *other* ≠ *unit* · **unit-active?**′ *other* = **unit-active?** *other* ∧ **unit-succeeded?**′ *other* = **unit-succeeded?** *other* ∧ **unit-failed?**′ *other* = **unit-failed?** *other* ∧ **unit-stack**′ *other* = **unit-stack** *other* ∧ **unit-error**′ *other* = **unit-error** *other*.

#### Chapter 5

##### Action

> `Begin nested unit` opens a unit inside an active parent unit. Units nest strictly: a parent cannot become terminal while a unit nested in it is active. A reifying nested unit, such as the one that `@attempt` opens, turns its failure into data that its parent continues with. Any other nested failure propagates, so its parent cannot succeed. Cancellation is never reified: a nested unit that failed with a cancellation error prevents its parent's success, whichever boundary opened it. As a result, cancellation fails every unit of the cancelled task or root unit, from the innermost unit outward.

**`Units`**, **`Nesting`** ↝ Begin nested unit *parent*: `Unit`, **unit-active?** *parent*.

---

> Beginning a nested unit is beginning a unit that also records its parent. Whether its boundary reifies failure is the opener's choice, which the model leaves open here and holds fixed afterwards.

∃ *unit*: `Unit`, ¬**unit-active?** *unit*, ¬**unit-succeeded?** *unit*, ¬**unit-failed?** *unit* · **unit-active?**′ *unit* ∧ ¬**unit-succeeded?**′ *unit* ∧ ¬**unit-failed?**′ *unit* ∧ **unit-nested?**′ *unit* ∧ **unit-parent**′ *unit* = *parent* ∧ (∀ *other*: `Unit`, *other* ≠ *unit* · **unit-active?**′ *other* = **unit-active?** *other* ∧ **unit-succeeded?**′ *other* = **unit-succeeded?** *other* ∧ **unit-failed?**′ *other* = **unit-failed?** *other* ∧ **unit-stack**′ *other* = **unit-stack** *other* ∧ **unit-error**′ *other* = **unit-error** *other* ∧ **unit-nested?**′ *other* = **unit-nested?** *other* ∧ **unit-parent**′ *other* = **unit-parent** *other* ∧ **unit-reifying?**′ *other* = **unit-reifying?** *other*).



A failed unit exposes no stack. A failed submission leaves the session's
operand stack as it was before the submission began, and the partial stack of
any other failed unit is discarded with it.

Environment writes, I/O, and other permitted non-stack effects performed
before unit failure survive. A unit boundary may additionally cancel child
tasks as specified by the concurrency semantics. A unit is not a transaction
over the whole execution state.

#### Starting a unit

A *submission* is the source text that is used to start a new top-level unit. 

- **REPL**: one logical line is one submission. The reader continues the line
  (continuation prompt) while a delimiter or string is open, so a submission
  is the complete forms of one possibly-continued line.
  As an important consequence: an error in the REPL rolls back to the state
  before the line.
- **Script file, `-e`, stdin**: the whole source is a single submission. An
  error propagated upward will cause the process to exit.

Inside of running code, unit constructors are the primary way to create bounded
execution contexts:

- **`@attempt` and `@spawn`**: each runs its quotation as a new unit on an
  isolated substack (see Errors, Concurrency).
- **`@load`**: runs a source file as a new unit on an isolated substack. The
  file keeps its caller's authority to define, so a file loaded at the root
  defines into the session, and like a module body it must leave its stack
  empty. Its failure propagates to the enclosing unit.

### Application contexts

Three quotation-application behaviors exist:

- **Inline**: the quotation runs on the current stack. The inline words
  are `apply`, `dip`, `dip2`, `dip-n`, `both`, `branch`, `case`, `times`,
  and `for`, and the action quotations of `if`, `when`, `unless`, `cond`,
  `while`, and `linrec`. `for` pushes each element before it runs its quotation, so
  the values beneath the collection can hold running state:
  `0 0 [3 5 7] (|sum count x| sum x + count 1 +) for` leaves `15 3`. `for`
  places no contract on its quotation, and whatever each run consumes or
  leaves stays that way.
- **Measured**: the quotation runs on a substack that starts empty and takes
  operands from beneath as its words need them, so what it consumed, its
  footprint, is exactly what its words required. `above` and `below` then restore those
  values, in their original order, above or below the quotation's results.
  `cleave`, `bi`, and `tri` run each quotation this way from the same
  inputs, hold its results aside, and finally drop the inputs any quotation
  consumed. `spread` gives each quotation of a list its own inputs: the
  quotations run last to first, each consuming from the top of what the ones
  after it left, and their results replace everything consumed, in the order
  of the quotations; `bracket` is the spread of two quotations taken from
  the stack. The test quotations of `if`, `when`, `unless`, `cond`, `while`,
  and `linrec` run this way too: a test may consume, rearrange, or add values; its top value must
  be a 0/1 boolean, and its complete result is discarded and the previous stack
  state is restored before control continues. That restore, like a cleave's
  return to the same inputs, is the combinator not consuming: what the
  quotation read is not its result. A word that puts values back, such as
  `dip`, `above`, or `below`, is an ordinary stack operation and produces
  them, so `[[f] dip]` presents the same effect as the shuffle it replaces.
- **Isolated**: the quotation runs on a fresh substack per application,
  starting on its declared inputs, and its result count is checked
  against the contract. The isolated words are `each`, `zip-with`,
  `fold`, `fold1`, `scan`, `lex-cmp-with`, `update`, `stencil`, `unfold`,
  `infra`, `@attempt`, `@spawn`, `@each`, and `@defm`.

`if` and `branch` both choose between two quotations. `if` takes a test
quotation, so the values that the test reads stay on the stack for the chosen
quotation: `5 (0 >) (10 *) (pop 0) if` leaves `50`. `branch` takes a boolean
and consumes it, so it is the word for a condition whose inputs should not
stay on the stack, such as a stored boolean or a comparison of locals:
`(|n limit| n limit > ("over") ("under") branch)`. A test quotation could not
refer to `n` or `limit`, because a local is not visible in a nested quotation.

`if`, `cond`, `while`, and `linrec` report a bad test result in the same way, at
the form that called the word. They raise `` `type `` when the top value is not a
0/1 boolean, and `` `underflow `` when the stack holds no value to read.

Tail calls are guaranteed: through word calls, `if`, `cond`, `branch`, and every combinator's
documented tail position, iteration and tail recursion run in constant space
and never exhaust a host call stack.

### Explicit linear recursion

`linrec` has the ambient-row effect `( predicate base pre post -- ... )`; all
four parameters must be quotations. It applies them inline on the current
operand stack, using this recursion scheme:

```text
predicate true  -> base
predicate false -> pre; linrec; post
```

At every descent, `predicate` runs measured, as the application
contexts above describe. Its top result must be 0 or 1. On 1, `base` runs from
the restored state. On 0, `pre` runs from the restored state, the recursive
descent begins from `pre`'s resulting stack, and `post` runs after that descent
returns. Consequently the four applications share ambient stack state
intentionally; none has an isolated quotation contract. Fewer than four
operands raise `` `underflow ``, a parameter that is not a quotation raises
`` `type ``, and a missing or non-boolean predicate result follows the
ordinary guard behavior, raising `` `underflow `` or `` `type ``.

#### The `@` spelling convention

A leading `@` marks those words that apply their quotation **in a fresh unit**
— one unit per application for `@each` — and `@load`, which runs a file's
source the same way. No constructor reads the ambient stack across its unit
boundary.

`@` is an ordinary word character that the reader does not reserve. First-party
vocabulary follows the convention, and it is the recommended spelling for any
user-defined word that wraps its quotation in a unit.

#### The `*name*` spelling convention

Leading and trailing `*` mark a value dynamically supplied by the current
execution context rather than consumed from the operand stack. `*file*` returns
the source name attached to its currently executing reader-authored occurrence;
a definition therefore keeps reporting the file that authored its body when
another file calls it. Runtime-assembled code has no source provenance, so
`*file*` raises `` `domain `` there rather than falling back to its caller.
`*module*` returns the name of the module whose code is running, the name
`@defm` published it under even when the call came through an import, including
a construction body that has not yet published. At the root there is no
module, so `*module*` raises `` `domain ``. The stars are ordinary word characters with no reader
meaning, and the convention applies to shipped vocabulary without reserving the
spelling from user definitions.

#### A unit's initial stack

A unit started by `@attempt`, `@spawn`, `@defm`, or `@load` begins on an empty
stack, and one started by `@give` begins on the ports it was given, in list
order. 

## Bindings and namespaces

### Namespaces and names

Definitions live in *namespaces*, each a place definitions are current in. There
are three kinds:

```text
core           sealed; primitives and the prelude
session        → core
module         → core; one per module name, holding its current registration
```

Thus: depending on where it was written, a user-defined word is resolved first
either in the top-level session or in a module, and then in both cases in the
core if it's not found. If resolution fails it produces an `` `undefined-word `` 
error (see Core evaluation). Names are introduced and replaced, never
removed. 

Session-authored code may therefore shadow core definitions. A word written
in a module resolves against the public and private bindings of the module's
current registration, then against core, and never against the invoking
session. Core and prelude definitions resolve in core. There are no
other namespaces.

`core` is a reserved qualifier. A qualified word whose
module segment is `core` resolves its binding segment in core alone,
skipping the session and every module, so a shadowed core definition
remains reachable: after ``(2 *) `dup def``, `core.dup` still refers to the
stdlib definition. A name imported from `core` resolves the same way: after
`` `core (dup) import ``, `dup` refers to core's `dup`.

Shadowing a core name is allowed but reported. When a `def`, `set`, or `import`
at top level introduces a session name that is also a public core name, a
warning is written to the diagnostic stream. Sealing a module whose definitions
or imports include a public core name writes one warning per such name, each identifying
the module. Standard-library modules shadow core names deliberately and are not
reported. The binding takes effect either way, and `core.` still reaches the
core word.

Standard-library module names are reserved too. Only the standard library
registers them, so a qualified name under one means the embedded module in
every namespace, whether or not it has loaded; an implementation may load it on
first use. `@defm` with a standard-library module name raises
`` `domain ``. A
dotted name below one, such as `dict.extra`, is an ordinary module name.

Every activation has a **current namespace**. A word belonging to a module runs with
that module as its current namespace; every other word, whether a session
definition, a core primitive, or a prelude word, runs in its caller's namespace.
Outside any module word the current namespace is the session, or the module under
construction in a module's construction body. The current namespace decides where
definition words write, what `*module*` reports, and the namespace a symbol built at
run time links to. A core word such as `*module*` written in an escaped
quotation runs in its caller's namespace, so it reports the caller's module, or
raises `` `domain `` when the current namespace is the session.

### Where a word resolves

Every word occurrence resolves first in the namespace it was written in, and if
there's no binding in that namespace, then in core.

An occurrence gets its namespace in one of three ways:

- The reader gives a word the namespace its source is read into: the session, or
  core for the prelude.
- `@defm` gives every word of a module body the module as its namespace (see
  [Construction and definitions](#construction-and-definitions)).
- A symbol built at run time by `qualify`, `symbol`, `intern`, or native code
  takes the current namespace of the activation that built it, so a quotation
  assembled from strings resolves where it was assembled, not where it is
  later called. 

Individual words link to their own namespaces; thus a quotation could consist of
words which resolve in different contexts. ECL therefore has syntactic closure
without value capture: a word keeps the namespace it was written in, while a
quotation value captures no bindings and no ordinary values.

Two consequences follow:

#### Core words can't have their behaviour changed

A primitive or prelude definition was written in core, and thus the words it
invokes are resolved there only. The words *can* be shadowed in session code,
but the shadow will only apply within the session. 

```ecl
  1 wrap                                  
[1] # wrap is defined as (() cons)
  (pop pop 42) `cons def 1 wrap          
[1] # `cons` has been shadowed in session namespace, 
    # but wrap was defined in the core and thus retains its semantics
  (pop pop 42) `cons def 1 [] cons
42 # inside the session, `cons` has a new sense
  (pop pop 42) `cons def (() cons) `wrap def 1 wrap    
42 # other words defined in the session namespace also pick up the new sense
```

#### Code passed between namespaces resolves where it was written 

Any word which takes a quotation can execute the quotation *without* changing
that quotation's semantics, even if the word and the quotation were defined in
different places (eg., in a module and the session, or in the session and in
core...). This is the quality of "syntactic closure": quotation *bindings* are
stable when used as callbacks, even absent of lexical scoping.

Every module name means the same registration wherever a word naming it is
written or run.

What `@defm` may register follows the unit running it, not where the word was
written: while a file found by module search loads, only the modules that file
declares (see `ENVIRONMENT.md`); while an embedded module loads, any name;
and otherwise any name the standard library does not reserve. A task, and a
file read by `@load`, register as any other code does.

### Definition annotations

A definition may place one annotation quotation immediately before its body:

```ecl
(body) `name def
(before -- after) (body) `name def
(: "Documentation.") (body) `name def
(before -- after : "Documentation.") (body) `name def
```

The annotation is ordinary quotation data and is recognized only when it
contains a top-level word `--` or `:`. Nested markers and the quoted symbols ``
`-- ``/`` `: `` are inert. A recognized annotation is validated as a whole
before the binding publishes: at most one marker of each kind, `--` before `:`,
and one string after `:`. A malformed recognized annotation raises a
`` `domain `` error. 

Annotations are optional everywhere. Module `def`/`defp` accept the same four
forms as top-level `def`: no annotation, effect only, documentation only, or
both. A top-level effect is reflective metadata only, whereas a module word's
declared effect functions as a runtime arity contract, checked dynamically
against the observed effect when the word calling it was written outside its
module (violation: `` `contract ``). Where the calling word was written
decides, not where it runs: a session quotation that module code applies is
checked, and a module's own quotation that the session applies is not. An
omitted module effect means there is no such check. 

#### Variable rows

The token `...` stands for a variable row: zero or more values whose count
the effect does not fix. Each portion of an effect may hold one `...`, at any
position among its named elements: 

```ecl
(result on-ok on-err -- ...) (body) `case def
(... n -- list) (body) `pack def
(x (... -- ...) -- ... x) (body) `peek def
```

Variable rows can appear on either side of the `--`, and denote that the
word in question either consumes or pushes (respectively) a number of values
not known statically, or variable dependent on runtime behaviour.

These can be combined with ordinary stack effect variables: for instance, `(
... x --- )` denotes that the word expects at least one value on the stack, but
may consume more below it.

#### Quotation elements

An annotation element is a word or a nested effect. A nested effect describes the
quotation that occupies that position, including an optional label as the
first element:

```ecl
(collection (a -- b) -- collection) (body) `each def
(bool (then: -- ...) (else: -- ...) -- ...) (body) `branch def
```

The words `--`, `:`, and `...` are reserved against binding: they remain
legal symbol values and can be built into annotations at runtime, but cannot be
introduced as definitions, values, locals, module names, imports, exports, or
native entries. An attempt to bind one raises `` `domain ``, and using one
as a local name is a parse error. Longer names containing the same punctuation remain legal.

## Pervasion and conformability

Scalar arithmetic and comparison words are *pervasive*: they recurse
through nesting to atoms, ragged lists included, by leading-axis pairwise
descent:

- An atom extends to every element of a list: `10 [1 2 3] +` is
  `[11 12 13]`.
- Two lists pair elementwise at each level and recurse; a top-level length
  mismatch is a `` `conform `` error.
- Dicts pervade over their values, preserving keys. A dict with a dict
  aligns by key: matching keys combine, unmatched keys pass through
  unchanged (union with identity fill).

Selection operations use the same recursive shape rule on their selector
rather than on the collection value. For a list collection, `at`, `put`, and
`update` descend a nested list selector to integer leaves. `at` preserves the
selector shape, `put` conforms a replacement value to it with atom extension,
and `update` applies its unary quotation at each leaf in left-to-right order.

For a dictionary, the selector is always one atomic whole-value key, even when
that key is a list. `dict.put` likewise assigns one whole key and value. The
`dict.at`, `dict.at-or`, `dict.update`, `dict.take`, `dict.del`, and
`dict.split` adapters traverse an outer list of whole keys without descending
into those keys.

## Numbers

- Numeric operations treat chars as their backing codepoint. Thus, `\a 1 +` is
  `98`, `\a \b -` is `-1`, `\a \b <` is `1`, and `"ab" sum` is `195`. A string
  enters arithmetic and comparison as the int vector of its codepoints; `char`
  converts back. The one exception is a total that performs no arithmetic step:
  `"a" sum` and `"a" product` return the sole element unchanged, so the result
  is `\a`.
- Arithmetic on int64 that overflows is an `` `overflow `` error — no wrapping, no
  promotion to float or bignum. Scalar and array arithmetic behave identically.
- `/` is float division. `div` is checked integer division, floored toward
  negative infinity; `mod` is its remainder and takes the sign of the divisor,
  so `x y div y * x y mod +` is `x`. Division by zero raises `` `domain ``.
- Float arithmetic follows IEEE 754, so a finite computation may produce
  `inf` or `-inf`: overflow (`1e308 10 *`), poles (`0 log` is `-inf`), and
  division of a nonzero number by zero (`1 0 /` is `inf`, `1 -0.0 /` is
  `-inf`). Any operation whose IEEE result would be NaN raises `` `domain `` (e.g.
  `-1 log`, `0 0 /`, `inf -inf +`). NaN therefore never occurs in the
  language.
- `floor`, `ceil`, and `round` return int64 (`` `overflow `` when the result
  exceeds the range): their results are indices and mask material, and int-ness
  keeps integer pipelines integer. `pow` returns float.
- `str` output for numbers round-trips (see Printing); float equality is
  numeric everywhere (see Equality).
- The bitwise words `band`, `bor`, `bxor`, `bnot`, `bsl`, and `bsr` read an int
  as its 64-bit two's-complement pattern; they are otherwise int-only, so a
  float raises `` `type `` rather than being coerced. They never overflow — `bsl`
  truncates bits off the top where `*` would raise. Their `count` operand is the one place they can fail on a value: a shift
  outside `0..63` raises `` `domain ``. They pervade and align dicts like every
  other pervasive word.
- The wrapping words `+%`, `-%`, and `*%` are the integer sum, difference, and
  product modulo 2^64 in two's complement: where `+`, `-`, and `*` raise
  `` `overflow ``, they wrap. They are
  int-only like the bitwise words (a float raises `` `type ``), and with
  `band` they give arithmetic modulo any power of two up to 2^64.

## Randomness

Randomness is *counter-based*: a generator state is a two-element list `[key
counter]`. `rand.int`, `rand.ints`, and `rand.float` each take a state and
return the advanced state alongside the result.

`rand.entropy` is the only word that reads the host, and the only
nondeterministic word in the language. A program is reproducible unless it
explicitly seeds from `rand.entropy`.

## Chars and strings

A string is a rank-1 char vector; there is no separate string type. `len`,
`at`, `reverse`, and list applications of `each` and `for` operate on
codepoints. UTF-8 exists only at IO boundaries: source files and
`io.prin`/`io.pp` encode and decode UTF-8, and invalid UTF-8 on input is an
error. Char semantics are codepoint semantics: grapheme segmentation,
normalization, non-ASCII case mapping, and locale collation are not provided,
so composed and decomposed `"café"` have lengths 4 and 5. 

### Conversions

Conversion between kinds is explicit. `chars` yields a value's text content as
a string. For bytes that are not valid UTF-8, `chars` raises `` `domain ``
with `` `reason `invalid-utf8 ``. `bytes` is the inverse: it encodes a string as UTF-8 and
returns a byte list unchanged. `int` accepts an int, a string in the
integer-literal grammar, or a char, whose codepoint it returns. `float` accepts
a float, an int, or a string in the numeric-literal grammar. `char` accepts a
char or a string, returned unchanged, an int in the Unicode scalar range, or a
list of such ints and chars. A string outside the literal grammar raises
`` `parse ``, an int outside the scalar range raises `` `domain ``, and every
other operand kind raises `` `type ``. `str` remains the readable representation and `parse` remains
the reader; neither is a conversion.

Symbol conversion is split so that programs cannot grow the interned name space
by accident. `symbol` accepts a symbol unchanged and converts a string only
when that spelling is already interned, failing `` `domain `` otherwise.
`intern` accepts the same operands and creates the symbol when the spelling is
new. Both raise `` `domain `` for a string that is not a valid symbol
spelling.
The interned name space grows only through reading source, `parse`, `intern`,
and the module loaders; words that materialize values from external data
produce strings, never symbols. A symbol built from a string is the same value
as the symbol read from source, so `"dup" symbol wrap apply` executes `dup`.

## Modules

A module is code published under a name: a *registration* assigns an immutable
module image to a public name, and a per-session registry maps symbols to
registrations. Modules are not values. 

### Operations

- `@defm` has the signature ``( annotation? body `module-name -- )``. It
  validates the name before evaluating anything. A name that is not a symbol
  raises `` `type ``. A name that is not a valid module path, the reserved
  name `core`, or a standard-library module name raises `` `domain ``. In
  each of these cases the body never runs. With a valid name, `@defm` runs the
  body in a fresh, isolated environment, seals the resulting image (its
  environment and its definitions), and publishes that image as the
  registration's new generation. A body that leaves one or more values on its
  stack raises `` `domain `` at completion and publishes nothing. A body failure publishes nothing.
- Module annotation never has a stack effect, only a docstring. `` `m
  module-doc `` returns the current generation's documentation. For a module
  without documentation, or for `` `core ``, it raises `` `domain ``.

**Imports:** ECL_VALUES

##### Contexts

**`Calls`**, **`Registry`**

#### Chapter 1

##### Domains

`RegistryName`, `BindingName`, `Word`

##### Rules

**word-module** *word*: `Word` ⇒ `RegistryName`.

**word-binding** *word*: `Word` ⇒ `BindingName`.

**written-in-module?** *word*: `Word` ⇒ `Bool`.

##### Action

> This model is normative for three subjects. The first is registry names, generations, and publication, including the construction of the images that they publish. The second is abstract definitions and their visibility. The third is call contexts. Modules are pure code. A registration holds no operand stack and no state of its own, and a generation is only an image published under a name.  It deliberately abstracts over source spelling and name validation. It also abstracts over construction-body evaluation (including the refusal of a body that leaves values on its stack), concrete and nested values, error construction and propagation, task and unit ownership, scheduling and fairness, and storage reclamation. The surrounding language specification governs those subjects. The begin and complete actions mark the points at which concurrent operations can interleave, and they are not ECL words. Contexts grant formal write authority, and they do not denote runtime values or additional language state. An `InvocationContext` is either the top-level evaluator or the exact active call that performs a registry mutation.  A call selects a registry name's current image and a binding in it in one atomic action, when the call begins, so code written before a replacement reaches the replacement at its next call. The word a call begins from denotes a module name and a binding name, fixed where it was written. A word written in that module may select any of the module's bindings, and any other word may select only a public binding. Explicit lookup performs the same fresh selection each time it runs.

**`Calls`** ↝ Begin call *word*: `Word`.

---

**module?** (**word-module** *word*).

∃ *call*: `Call`, *image*: `Image`, *definition*: `Definition`, ¬**call-created?** *call*, *image* = **image-of** (**word-module** *word*), **binding-present?** *image* (**word-binding** *word*), *definition* = **definition-at** *image* (**word-binding** *word*), (**written-in-module?** *word* ∨ **public?** *definition*) · **call-created?**′ *call* ∧ **call-active?**′ *call* ∧ **call-image**′ *call* = *image* ∧ **call-definition**′ *call* = *definition* ∧ (∀ *other*: `Call`, *other* ≠ *call* · **call-created?**′ *other* = **call-created?** *other* ∧ **call-active?**′ *other* = **call-active?** *other* ∧ **call-image**′ *other* = **call-image** *other* ∧ **call-definition**′ *other* = **call-definition** *other*).

#### Chapter 2

##### Domains

> The model has one kind of module object: an immutable image, published under one module name as one generation. An image exists only as a published generation, and no program can hold an image any other way. Reload publishes a new image under the same name, and the image that it replaces becomes superseded: the image is still published, but its name no longer maps to it. No action removes a registration, and no superseded image becomes current again, because a registration always publishes a fresh image.  Definitions are immutable background relations. Each definition belongs to one image and one binding name. Binding names are unique within an image, and a definition's visibility controls which calls may select it. The model begins with no published images, occupied names, or calls. Domain atoms are possibilities rather than initially existing language values.  No call begins in a superseded image, because a word holds the name of the module it was written in, and never an image.

`Call`.

`Image`.

`Definition`.

`InvocationContext`.

##### Rules

{**`Calls`**} **call-active?** *call*: `Call` ⇒ `Bool`.

{**`Calls`**} **call-created?** *call*: `Call` ⇒ `Bool`.

{**`Calls`**} **call-image** *call*: `Call` ⇒ `Image`.

{**`Calls`**} **call-definition** *call*: `Call` ⇒ `Definition`.

**call-invocation?** *invoker*: `InvocationContext` ⇒ `Bool`.

**invocation-call** *invoker*: `InvocationContext` ⇒ `Call`.

{**`Registry`**} **module?** *name*: `RegistryName` ⇒ `Bool`.

{**`Registry`**} **image-of** *name*: `RegistryName` ⇒ `Image`.

{**`Registry`**} **image-published?** *image*: `Image` ⇒ `Bool`.

{**`Registry`**} **image-name** *image*: `Image` ⇒ `RegistryName`.

**binding-present?** *image*: `Image`, *name*: `BindingName` ⇒ `Bool`.

**definition-at** *image*: `Image`, *name*: `BindingName` ⇒ `Definition`.

**definition-image** *definition*: `Definition` ⇒ `Image`.

**definition-name** *definition*: `Definition` ⇒ `BindingName`.

**public?** *definition*: `Definition` ⇒ `Bool`.

---

∀ *image*: `Image`, *name*: `BindingName`, **binding-present?** *image* *name* · **definition-image** (**definition-at** *image* *name*) = *image* ∧ **definition-name** (**definition-at** *image* *name*) = *name*.

∀ *left*: `Definition`, *right*: `Definition`, **definition-image** *left* = **definition-image** *right*, **definition-name** *left* = **definition-name** *right* · *left* = *right*.

initially ∀ *image*: `Image`, *name*: `BindingName`, **binding-present?** *image* *name* · **definition-image** (**definition-at** *image* *name*) = *image* ∧ **definition-name** (**definition-at** *image*
*name*) = *name*.

initially ∀ *left*: `Definition`, *right*: `Definition`, **definition-image** *left* = **definition-image** *right*, **definition-name** *left* = **definition-name** *right* · *left* = *right*.

> A live name maps to its current generation, which is published under it.

∀ *registry-name*: `RegistryName`, **module?** *registry-name* · **image-published?** (**image-of** *registry-name*) ∧ **image-name** (**image-of** *registry-name*) = *registry-name*.

> A published image's name stays live.

**image-published?** *image* → **module?** (**image-name** *image*).

**call-active?** *call* → **call-created?** *call*.

**call-active?** *call* → **image-published?** (**call-image** *call*) ∧ **definition-image** (**call-definition** *call*) = **call-image** *call*.

initially ∀ *image*: `Image` · ¬**image-published?** *image*.

initially ∀ *registry-name*: `RegistryName` · ¬**module?** *registry-name*.

initially ∀ *call*: `Call` · ¬**call-created?** *call* ∧ ¬**call-active?** *call*.

∃ *invoker*: `InvocationContext` · ¬**call-invocation?** *invoker*.

initially ∃ *invoker*: `InvocationContext` · ¬**call-invocation?** *invoker*.

#### Chapter 3

##### Action

> `Register` is the publication that `@defm` performs. It constructs a fresh image and publishes it in one step, because no program can access an image between construction and publication. It is an ordered upsert. Publishing under a module name that has no registration creates the registration, and publishing under an existing module name supersedes that name's current image. The new image keeps nothing else from the old one. The supplied invocation context is the top-level evaluator or the exact call that performs the mutation.

**`Registry`** ↝ Register *invoker*: `InvocationContext`, *image*: `Image`, *module-name*: `RegistryName`, ¬**image-published?** *image*.

---

**module?**′ *module-name* ∧ **image-of**′ *module-name* = *image* ∧ (∀ *other-name*: `RegistryName`, *other-name* ≠ *module-name* · **module?**′ *other-name* = **module?** *other-name* ∧ **image-of**′ *other-name* = **image-of** *other-name*) ∧ **image-published?**′ *image* ∧ **image-name**′ *image* = *module-name* ∧ (∀ *other-image*: `Image`, *other-image* ≠ *image* · **image-published?**′ *other-image* = **image-published?** *other-image* ∧ **image-name**′ *other-image* = **image-name** *other-image*).

#### Chapter 4

##### Action

> `Complete call` ends the call after its invocation has completed. Calls are split into begin and complete actions only to express publications that run concurrently with a call. In the language, the invocation remains one operation.

**`Calls`** ↝ Complete call *completed*: `Call`, **call-active?** *completed*.

---

**call-created?**′ *completed* = **call-created?** *completed* ∧ ¬**call-active?**′ *completed* ∧ **call-image**′ *completed* = **call-image** *completed* ∧ **call-definition**′ *completed* = **call-definition** *completed* ∧ (∀ *other*: `Call`, *other* ≠ *completed* · **call-created?**′ *other* = **call-created?** *other* ∧ **call-active?**′ *other* = **call-active?** *other* ∧ **call-image**′ *other* = **call-image** *other* ∧ **call-definition**′ *other* = **call-definition** *other*).



### Construction and definitions

Inside a module body, `def` and `set` create public bindings, and `defp` and
`setp` create private ones. Module bindings accept the same optional annotations
as top-level ones, so a module word may be unannotated, documentation-only,
effect-only, or both.

Executing a module body constructs a fresh image. `@defm` creates the image,
and gives every word in the body the module as its namespace. This is how new,
bounded namespaces are created, without introducing lexical scoping. Instead, each
module namespace has a simple, two-part resolution path: module words are looked up
first in the module namespace, and then in core.

Module namespaces don't nest. A module body may define another module
with `@defm`, but that registration creates an independent module with its
own name and lifetime. Given `` (( ... ) `n @defm ) `m @defm ``, the inner
module is registered under the name `n`, not `m.n`.

### Registering and re-registering

Once a module image is created, it's registered under the name passed to
`@defm`. This isn't atomic, in the sense that construction can succeed and then
registration can fail (for instance, another call can race to register the
name)---but if this occurs the module image shouldn't be observable. 

Rerunning `@defm` with the same name publishes a new module image and re-links
to it from the image registry. A word written in the module and a qualified
name `m.x` both resolve in the registration current when they are reached, so
all code is routed to the new image at its next word, code running under the
predecessor included.

A construction body's own words follow the same rule: they resolve in the
registration current while the body runs, which is the predecessor during a
re-registration and core alone the first time a name is registered. What the
body has staged is not yet registered, so the body cannot call it.

### Imports and qualified names

`import` consumes a module-name symbol and a list of attribute symbols, then
publishes those attributes under the same names in the current environment.

`import` validates the spelling of every operand before publishing the first
name: a malformed operand raises `` `type ``, and a malformed name raises
`` `domain ``.
It does not load the module and does not check the attributes. Both happen when
an imported word is reached, and a missing or private attribute then raises
`` `undefined-word ``.

Imports behave like a simple alias (as opposed to capturing or republishing the
actual contents of the aliased word). This makes import cycles possible. An
imported word whose aliases never reach a definition raises a `` `domain ``
error where it is reached. Because an import is only an alias for the qualified word,
there's no loading-order dependency between modules, and modules may import
from each other.

A qualified name looks like `module-name "." word`, where `word` can't contain
any dots but `module-name` can. Core words aren't in their own module, but the
synthetic module-name `core` allows qualified access to that namespace. This allows
reference to any core word that's been shadowed in the current namespace. 

`qualify` is the word that constructs qualified names at run time. It builds a
symbol from any module-name symbol (including `core`) and a binding symbol.

Qualified names can be resolved and executed with `execute`.

### Tests

Tests are a distinct module-owned namespace. ``annotation? (body) `name test``
accepts the same optional effect and documentation forms as `def`. Being
defined inside a module, tests can invoke both private and public words, but
they're only exposed under `ecl test`.

Test discovery and execution form a closed Session mode. There are two words
that are valid exclusively in a test session: `tests` and `@test`.  

Under the test session, the word `tests` returns test
descriptors---dictionaries containing test metadata---for all tests in all
available modules. The word `@test`, given a test descriptor, runs the test and
returns a result value.

These constitute the minimal language-level apparatus for discovering and
running tests. They can then be called by user-level ECL code to form
arbitrarily complex or expressive test runners. ECL ships with a simple default
test runner at `test.default.run`, and will choose that word as the test runner
if `ecl test` is called without a `--runner` argument.

## Concurrency

**Imports:** ECL_UNITS

##### Contexts

**`Concurrency`**, **`Mailboxes`**

#### Chapter 1

##### Domains

> This model is normative for structured task identity, attachment to the general unit lifecycle, task ownership, cached terminal results, observation by `task.await`, deadline expiry, cancellation, the requirement that a task quiesce the tasks it owns before its attached unit becomes terminal, and the lifecycle of the messages a task's mailbox holds.  It abstracts over evaluator steps, scheduling policy, elapsed time, I/O interleaving, handle storage and lexical scope, and the selection algorithms used by `task.await-any`, sequential awaits, and `@each`. The surrounding language specification governs those operations. A conforming scheduler may run runnable tasks serially, because the model promises lifetime and result semantics but promises neither simultaneous progress nor fairness. Task capabilities are immutable ECL values and may be shared. The mutable evaluation state of each task remains confined to its attached unit.  Task scopes exist at two places: the session root and each spawned task. A spawn is owned by the task whose attached unit is executing it, or by the session root when no task is executing. Nested units, such as `@attempt`, `@load`, and module construction, are stack transactions and never owners. A task spawned inside one of them belongs to the enclosing task scope, and that unit's success or failure does not affect the task. The session root closes only at `exit` or session end, which this model leaves outside its actions.  A created task permanently refers to one attached unit and is owned either by the session root or by one other task. Its capability is an ECL value of the task kind. No two task identities attach to the same unit or expose the same capability value. `task-owner` is meaningful only for a task that is not root-owned, so every proposition that reads it has a guard for that case.

`Task`.

> Every task owns one mailbox, open exactly while its attached unit is active. A message is created by `task.send` addressed to one task and is queued until that task receives it or its mailbox closes. Message payloads, capacity and parking, per-sender order, and the handle check on send are governed by the surrounding specification. The model represents only a message's existence, its target, and its lifecycle of queued, received, and discarded.

`Message`.

##### Rules

{**`Concurrency`**} **task-created?** *task*: `Task` ⇒ `Bool`.

{**`Concurrency`**} **task-unit** *task*: `Task` ⇒ `Unit`.

{**`Concurrency`**} **root-owned?** *task*: `Task` ⇒ `Bool`.

{**`Concurrency`**} **task-owner** *task*: `Task` ⇒ `Task`.

**task-capability** *task*: `Task` ⇒ `Value`.

{**`Mailboxes`**} **message-created?** *message*: `Message` ⇒ `Bool`.

{**`Mailboxes`**} **message-target** *message*: `Message` ⇒ `Task`.

{**`Mailboxes`**} **received?** *message*: `Message` ⇒ `Bool`.

{**`Mailboxes`**} **discarded?** *message*: `Message` ⇒ `Bool`.

---

> Every created task has a task-valued capability and attaches to a unit that has begun. A task not owned by the root is owned by a distinct created task.

**task-created?** *task* → **value-type** (**task-capability** *task*) = **task-type** ∧ (**unit-active?** (**task-unit** *task*) ∨ **unit-succeeded?** (**task-unit** *task*) ∨ **unit-failed?** (**task-unit** *task*)).

**task-created?** *task* ∧ ¬**root-owned?** *task* → **task-created?** (**task-owner** *task*) ∧ **task-owner** *task* ≠ *task*.

> Attached units are unique to their task identities.

∀ *left*: `Task`, *right*: `Task`, **task-created?** *left*, **task-created?** *right*, **task-unit** *left* = **task-unit** *right* · *left* = *right*.

> Created tasks have distinct capability values.

∀ *left*: `Task`, *right*: `Task`, **task-created?** *left*, **task-created?** *right*, **task-capability** *left* = **task-capability** *right* · *left* = *right*.

> A created message addresses a created task and is in at most one terminal state. A message is queued when it has been created and has been neither received nor discarded. The target of a queued message is still active, because closing a mailbox discards every message it holds.

**message-created?** *message* → **task-created?** (**message-target** *message*) ∧ ¬(**received?** *message* ∧ **discarded?** *message*).

**message-created?** *message* ∧ ¬**received?** *message* ∧ ¬**discarded?** *message* → **unit-active?** (**task-unit** (**message-target** *message*)).

> Initially no task identity or message has been created.

initially ∀ *task*: `Task` · ¬**task-created?** *task*.

initially ∀ *message*: `Message` · ¬**message-created?** *message*.

#### Chapter 2

##### Action

> `Spawn task under task` and `Spawn task under root` are the formal `@spawn` boundary. The action chooses both a fresh task identity and a fresh unit identity, attaches them permanently, and records the owning task or the session root.

**`Units`**, **`Concurrency`** ↝ Spawn task under task *owner*: `Task`, **task-created?** *owner*, **unit-active?** (**task-unit** *owner*), ¬**unit-succeeded?** (**task-unit** *owner*), ¬**unit-failed?** (**task-unit** *owner*).

---

> Spawning creates one task and one attached active unit. Both identities are fresh, the owner is recorded, and all previously created task and unit state is preserved.

∃ *task*: `Task`, *child*: `Unit`, ¬**task-created?** *task*, ¬**unit-active?** *child*, ¬**unit-succeeded?** *child*, ¬**unit-failed?** *child* · **task-created?**′ *task* ∧ **task-unit**′ *task* = *child* ∧ ¬**root-owned?**′ *task* ∧ **task-owner**′ *task* = *owner* ∧ **value-type** (**task-capability** *task*) = **task-type** ∧ (∀ *existing*: `Task`, **task-created?** *existing* · **task-capability** *task* ≠ **task-capability** *existing*) ∧ **unit-active?**′ *child* ∧ ¬**unit-succeeded?**′ *child* ∧ ¬**unit-failed?**′ *child* ∧ **unit-error**′ *child* = **unit-error** *child* ∧ (∀ *other-task*: `Task`, *other-task* ≠ *task* · **task-created?**′ *other-task* = **task-created?** *other-task* ∧ **task-unit**′ *other-task* = **task-unit** *other-task* ∧ **root-owned?**′ *other-task* = **root-owned?** *other-task*) ∧ (∀ *other-task*: `Task`, *other-task* ≠ *task* · **task-owner**′ *other-task* = **task-owner** *other-task*) ∧ (∀ *other-unit*: `Unit`, *other-unit* ≠ *child* · **unit-active?**′ *other-unit* = **unit-active?** *other-unit* ∧ **unit-succeeded?**′ *other-unit* = **unit-succeeded?** *other-unit* ∧ **unit-failed?**′ *other-unit* = **unit-failed?** *other-unit* ∧ **unit-stack**′ *other-unit* = **unit-stack** *other-unit* ∧ **unit-error**′ *other-unit* = **unit-error** *other-unit*).

#### Chapter 3

##### Action

> `Spawn task under root` is the same boundary when no task is executing. Code that runs outside every task, including a stack transaction there, spawns into the session's root task scope.

**`Units`**, **`Concurrency`** ↝ Spawn task under root.

---

∃ *task*: `Task`, *child*: `Unit`, ¬**task-created?** *task*, ¬**unit-active?** *child*, ¬**unit-succeeded?** *child*, ¬**unit-failed?** *child* · **task-created?**′ *task* ∧ **task-unit**′ *task* = *child* ∧ **root-owned?**′ *task* ∧ **value-type** (**task-capability** *task*) = **task-type** ∧ (∀ *existing*: `Task`, **task-created?** *existing* · **task-capability** *task* ≠ **task-capability** *existing*) ∧ **unit-active?**′ *child* ∧ ¬**unit-succeeded?**′ *child* ∧ ¬**unit-failed?**′ *child* ∧ **unit-error**′ *child* = **unit-error** *child* ∧ (∀ *other-task*: `Task`, *other-task* ≠ *task* · **task-created?**′ *other-task* = **task-created?** *other-task* ∧ **task-unit**′ *other-task* = **task-unit** *other-task* ∧ **root-owned?**′ *other-task* = **root-owned?** *other-task*) ∧ (∀ *other-task*: `Task`, *other-task* ≠ *task* · **task-owner**′ *other-task* = **task-owner** *other-task*) ∧ (∀ *other-unit*: `Unit`, *other-unit* ≠ *child* · **unit-active?**′ *other-unit* = **unit-active?** *other-unit* ∧ **unit-succeeded?**′ *other-unit* = **unit-succeeded?** *other-unit* ∧ **unit-failed?**′ *other-unit* = **unit-failed?** *other-unit* ∧ **unit-stack**′ *other-unit* = **unit-stack** *other-unit* ∧ **unit-error**′ *other-unit* = **unit-error** *other-unit*).

#### Chapter 4

##### Rules

> A task's terminal result is a single immutable ECL value. A successful attached unit yields the exact ordered terminal stack in an `'ok` envelope, and a failed attached unit yields its unchanged error value in an `'err` envelope. Because `task-result` is immutable, every observation of a terminal task's result produces the same value.

**task-result** *task*: `Task` ⇒ `Value`.

---

> Successful tasks have successful result envelopes.

**task-created?** *task* ∧ **unit-succeeded?** (**task-unit** *task*) → **successful-result-value?** (**task-result** *task*).

> The successful result payload is the attached unit's terminal stack list value.

**task-created?** *task* ∧ **unit-succeeded?** (**task-unit** *task*) → **successful-result-values** (**task-result** *task*) = **unit-stack** (**task-unit** *task*).

> Failed tasks have failed result envelopes containing the unit's exact error value.

**task-created?** *task* ∧ **unit-failed?** (**task-unit** *task*) → **failed-result-value?** (**task-result** *task*).

**task-created?** *task* ∧ **unit-failed?** (**task-unit** *task*) → **failed-result-error** (**task-result** *task*) = **unit-error** (**task-unit** *task*).

> A task's attached unit may become terminal only after every task it owns is terminal. Applying the same rule recursively gives structured quiescence for the complete descendant task tree. This is the task-scope part of the rule that a failed task leaves nothing running.

∀ *owner*: `Task`, **task-created?** *owner*, (**unit-succeeded?** (**task-unit** *owner*) ∨ **unit-failed?** (**task-unit** *owner*)) · ∀ *task*: `Task`, **task-created?** *task*, ¬**root-owned?** *task*, **task-owner** *task* = *owner* · **unit-succeeded?** (**task-unit** *task*) ∨ **unit-failed?** (**task-unit** *task*).

#### Chapter 5

##### Action

> `Send` is the formal `task.send`: it creates one message addressed to an active task. Sending to a task whose attached unit is terminal fails and creates nothing, and the surrounding specification defines that failure. Parking under pressure is outside the model.

**`Mailboxes`** ↝ Send *target*: `Task`, **task-created?** *target*, **unit-active?** (**task-unit** *target*).

---

∃ *message*: `Message`, ¬**message-created?** *message* · **message-created?**′ *message* ∧ **message-target**′ *message* = *target* ∧ ¬**received?**′ *message* ∧ ¬**discarded?**′ *message* ∧ (∀ *other*: `Message`, *other* ≠ *message* · **message-created?**′ *other* = **message-created?** *other* ∧ **message-target**′ *other* = **message-target** *other* ∧ **received?**′ *other* = **received?** *other* ∧ **discarded?**′ *other* = **discarded?** *other*).

#### Chapter 6

##### Action

> `Receive` is the formal `task.receive`: the receiving task takes one queued message addressed to it. Which queued message is taken is governed by the surrounding specification's ordering rule.

**`Mailboxes`** ↝ Receive *receiver*: `Task`, *message*: `Message`, **task-created?** *receiver*, **unit-active?** (**task-unit** *receiver*), **message-created?** *message*, **message-target** *message* = *receiver*, ¬**received?** *message*, ¬**discarded?** *message*.

---

**received?**′ *message*.

¬**discarded?**′ *message*.

**message-created?**′ *message*.

**message-target**′ *message* = **message-target** *message*.

∀ *other*: `Message`, *other* ≠ *message* · **message-created?**′ *other* = **message-created?** *other* ∧ **message-target**′ *other* = **message-target** *other* ∧ **received?**′ *other* = **received?** *other* ∧ **discarded?**′ *other* = **discarded?** *other*.

#### Chapter 7

##### Action

> `Complete spawned task successfully` is the concurrency-layer use of the general unit success transition. The evaluator supplies the final stack. The attached unit can become terminal only after its own task scope has quiesced.

**`Units`**, **`Concurrency`**, **`Mailboxes`** ↝ Complete spawned task successfully *task*: `Task`, *result*: `Value`, **task-created?** *task*, **unit-active?** (**task-unit** *task*), **value-type** *result* = **list-type**, (∀ *child*: `Task`, **task-created?** *child*, ¬**root-owned?** *child*, **task-owner** *child* = *task* · **unit-succeeded?** (**task-unit** *child*) ∨ **unit-failed?** (**task-unit** *child*)), (∀ *nested*: `Unit`, **unit-nested?** *nested*, **unit-parent** *nested* = **task-unit** *task* · ¬**unit-active?** *nested* ∧ (¬**unit-failed?** *nested* ∨ **unit-reifying?** *nested* ∧ ¬**cancelled-error?** (**unit-error** *nested*))).

---

¬**unit-active?**′ (**task-unit** *task*).

**unit-succeeded?**′ (**task-unit** *task*).

¬**unit-failed?**′ (**task-unit** *task*).

**unit-stack**′ (**task-unit** *task*) = *result*.

**unit-error**′ (**task-unit** *task*) = **unit-error** (**task-unit** *task*).

**successful-result-value?** (**task-result** *task*).

**successful-result-values** (**task-result** *task*) = *result*.

∀ *other*: `Unit`, *other* ≠ **task-unit** *task* · **unit-active?**′ *other* = **unit-active?** *other* ∧ **unit-succeeded?**′ *other* = **unit-succeeded?** *other* ∧ **unit-failed?**′ *other* = **unit-failed?** *other* ∧ **unit-stack**′ *other* = **unit-stack** *other* ∧ **unit-error**′ *other* = **unit-error** *other*.

∀ *candidate*: `Task` · **task-created?**′ *candidate* = **task-created?** *candidate* ∧ **task-unit**′ *candidate* = **task-unit** *candidate* ∧ **root-owned?**′ *candidate* = **root-owned?** *candidate*.

∀ *candidate*: `Task` · **task-owner**′ *candidate* = **task-owner** *candidate*.

> Becoming terminal closes the mailbox: every message still queued for this task is discarded, and nothing else about messages changes.

∀ *message*: `Message`, **message-created?** *message*, **message-target** *message* = *task*, ¬**received?** *message* · **discarded?**′ *message*.

∀ *message*: `Message`, ¬(**message-created?** *message* ∧ **message-target** *message* = *task* ∧ ¬**received?** *message*) · **discarded?**′ *message* = **discarded?** *message*.

∀ *message*: `Message` · **message-created?**′ *message* = **message-created?** *message* ∧ **message-target**′ *message* = **message-target** *message* ∧ **received?**′ *message* = **received?** *message*.

#### Chapter 8

##### Action

> `Complete spawned task with failure` is the concurrency-layer use of the general unit failure transition. The evaluator supplies the error. The attached unit becomes terminal after its own task scope has quiesced.

**`Units`**, **`Concurrency`**, **`Mailboxes`** ↝ Complete spawned task with failure *task*: `Task`, *error*: `Value`, **task-created?** *task*, **unit-active?** (**task-unit** *task*), **error-value?** *error*, (∀ *child*: `Task`, **task-created?** *child*, ¬**root-owned?** *child*, **task-owner** *child* = *task* · **unit-succeeded?** (**task-unit** *child*) ∨ **unit-failed?** (**task-unit** *child*)), (∀ *nested*: `Unit`, **unit-nested?** *nested*, **unit-parent** *nested* = **task-unit** *task* · ¬**unit-active?** *nested*).

---

¬**unit-active?**′ (**task-unit** *task*).

¬**unit-succeeded?**′ (**task-unit** *task*).

**unit-failed?**′ (**task-unit** *task*).

**unit-error**′ (**task-unit** *task*) = *error*.

**failed-result-value?** (**task-result** *task*).

**failed-result-error** (**task-result** *task*) = *error*.

∀ *other*: `Unit`, *other* ≠ **task-unit** *task* · **unit-active?**′ *other* = **unit-active?** *other* ∧ **unit-succeeded?**′ *other* = **unit-succeeded?** *other* ∧ **unit-failed?**′ *other* = **unit-failed?** *other* ∧ **unit-stack**′ *other* = **unit-stack** *other* ∧ **unit-error**′ *other* = **unit-error** *other*.

∀ *candidate*: `Task` · **task-created?**′ *candidate* = **task-created?** *candidate* ∧ **task-unit**′ *candidate* = **task-unit** *candidate* ∧ **root-owned?**′ *candidate* = **root-owned?** *candidate*.

∀ *candidate*: `Task` · **task-owner**′ *candidate* = **task-owner** *candidate*.

> Becoming terminal closes the mailbox: every message still queued for this task is discarded, and nothing else about messages changes.

∀ *message*: `Message`, **message-created?** *message*, **message-target** *message* = *task*, ¬**received?** *message* · **discarded?**′ *message*.

∀ *message*: `Message`, ¬(**message-created?** *message* ∧ **message-target** *message* = *task* ∧ ¬**received?** *message*) · **discarded?**′ *message* = **discarded?** *message*.

∀ *message*: `Message` · **message-created?**′ *message* = **message-created?** *message* ∧ **message-target**′ *message* = **message-target** *message* ∧ **received?**′ *message* = **received?** *message*.

#### Chapter 9

##### Action

> `Await task` applies only to a task whose attached unit is terminal, and it leaves both the unit state and the task state unchanged. It yields `task-result task`. Repeating the action is therefore safe, and it produces the cached result again. Parking and resumption before the await observes the terminal unit are scheduling details outside the model.

**`Concurrency`** ↝ Await task *observer*: `Unit`, *task*: `Task`, **unit-active?** *observer*, **task-created?** *task*, (**unit-succeeded?** (**task-unit** *task*) ∨ **unit-failed?** (**task-unit** *task*)).

---

∀ *candidate*: `Task` · **task-created?**′ *candidate* = **task-created?** *candidate* ∧ **task-unit**′ *candidate* = **task-unit** *candidate* ∧ **root-owned?**′ *candidate* = **root-owned?** *candidate*.

∀ *candidate*: `Task` · **task-owner**′ *candidate* = **task-owner** *candidate*.

#### Chapter 10

##### Action

> `Await task until deadline expires` is the timeout branch of `task.await-for`. It is available only while the attached unit is active. It yields a value that satisfies `timeout-result?`, and it leaves the task and the attached unit unchanged. A terminal task therefore takes precedence over deadline expiry, including at a zero deadline. Deadline measurement and parking are outside the model.

**`Concurrency`** ↝ Await task until deadline expires *observer*: `Unit`, *task*: `Task`, **unit-active?** *observer*, **task-created?** *task*, **unit-active?** (**task-unit** *task*).

---

∀ *candidate*: `Task` · **task-created?**′ *candidate* = **task-created?** *candidate* ∧ **task-unit**′ *candidate* = **task-unit** *candidate* ∧ **root-owned?**′ *candidate* = **root-owned?** *candidate*.

∀ *candidate*: `Task` · **task-owner**′ *candidate* = **task-owner** *candidate*.

#### Chapter 11

##### Action

> `Cancel active task` is ordinary unit failure with a cancellation error. The unit becomes terminal only after two conditions hold: the task's own descendants are quiescent, and every unit nested in its attached unit has failed. No nested boundary reifies that failure.

**`Units`**, **`Concurrency`**, **`Mailboxes`** ↝ Cancel active task *task*: `Task`, *error*: `Value`, **task-created?** *task*, **unit-active?** (**task-unit** *task*), **cancelled-error?** *error*, (∀ *child*: `Task`, **task-created?** *child*, ¬**root-owned?** *child*, **task-owner** *child* = *task* · **unit-succeeded?** (**task-unit** *child*) ∨ **unit-failed?** (**task-unit** *child*)), (∀ *nested*: `Unit`, **unit-nested?** *nested*, **unit-parent** *nested* = **task-unit** *task* · ¬**unit-active?** *nested*).

---

¬**unit-active?**′ (**task-unit** *task*).

¬**unit-succeeded?**′ (**task-unit** *task*).

**unit-failed?**′ (**task-unit** *task*).

**unit-error**′ (**task-unit** *task*) = *error*.

**failed-result-value?** (**task-result** *task*).

**failed-result-error** (**task-result** *task*) = *error*.

∀ *other*: `Unit`, *other* ≠ **task-unit** *task* · **unit-active?**′ *other* = **unit-active?** *other* ∧ **unit-succeeded?**′ *other* = **unit-succeeded?** *other* ∧ **unit-failed?**′ *other* = **unit-failed?** *other* ∧ **unit-stack**′ *other* = **unit-stack** *other* ∧ **unit-error**′ *other* = **unit-error** *other*.

∀ *candidate*: `Task` · **task-created?**′ *candidate* = **task-created?** *candidate* ∧ **task-unit**′ *candidate* = **task-unit** *candidate* ∧ **root-owned?**′ *candidate* = **root-owned?** *candidate*.

∀ *candidate*: `Task` · **task-owner**′ *candidate* = **task-owner** *candidate*.

> Becoming terminal closes the mailbox: every message still queued for this task is discarded, and nothing else about messages changes.

∀ *message*: `Message`, **message-created?** *message*, **message-target** *message* = *task*, ¬**received?** *message* · **discarded?**′ *message*.

∀ *message*: `Message`, ¬(**message-created?** *message* ∧ **message-target** *message* = *task* ∧ ¬**received?** *message*) · **discarded?**′ *message* = **discarded?** *message*.

∀ *message*: `Message` · **message-created?**′ *message* = **message-created?** *message* ∧ **message-target**′ *message* = **message-target** *message* ∧ **received?**′ *message* = **received?** *message*.

#### Chapter 12

##### Action

> Cancelling a terminal task is a no-op. Its cached result remains unchanged.

**`Units`**, **`Concurrency`** ↝ Cancel terminal task *task*: `Task`, **task-created?** *task*, (**unit-succeeded?** (**task-unit** *task*) ∨ **unit-failed?** (**task-unit** *task*)).

---

∀ *candidate*: `Unit` · **unit-active?**′ *candidate* = **unit-active?** *candidate* ∧ **unit-succeeded?**′ *candidate* = **unit-succeeded?** *candidate* ∧ **unit-failed?**′ *candidate* = **unit-failed?** *candidate* ∧ **unit-stack**′ *candidate* = **unit-stack** *candidate* ∧ **unit-error**′ *candidate* = **unit-error** *candidate*.

∀ *candidate*: `Task` · **task-created?**′ *candidate* = **task-created?** *candidate* ∧ **task-unit**′ *candidate* = **task-unit** *candidate* ∧ **root-owned?**′ *candidate* = **root-owned?** *candidate*.

∀ *candidate*: `Task` · **task-owner**′ *candidate* = **task-owner** *candidate*.



### Task ownership and observation

Every task has an *owner*: the task that spawned it, or the session root if it
was spawned outside any task. The *current task* is the task whose body is
running. The session root is not a task. Code running there can still wait on
a task or a port, and the wait blocks that submission. What it spawns or opens
is owned by the root, and `task.pending` reports the root's descendants.
A task's attached unit cannot become terminal while a task it owns is
active: its completion cancels the remaining owned tasks and waits for all
their descendants to quiesce. The session root releases what it owns only at
`exit` or session end. `task.pending` reports pending descendants in
deterministic spawn preorder.

### Spawning and awaiting tasks

`@spawn` is the fundamental concurrency constructor. Given a quotation, it
creates a new task that begins to evaluate that quotation. It immediately
pushes a handle to that task onto its caller's stack.

`@each` spawns one task per element and enforces exactly one result value
from each. It returns results in input order. After the leftmost
failure it cancels the remaining element tasks, waits for quiescence, and
re-raises that failure. Selection of the leftmost failure is independent of
schedule order. 

`task.await` parks the current task or root until its object finishes, and
places a result dictionary on the stack.

`task.await-any` accepts a nonempty task list and returns the selected index and
cached task result. Among tasks terminal when the operation begins, the lowest
input index wins; otherwise the first subsequent completion wins.

`exit` is available only at the root, outside `@attempt`. Elsewhere it
raises `` `domain ``. An allowed exit first cancels and quiesces every task the root
owns, then terminates the process with the supplied status.

### Mailboxes

Tasks communicate through *mailboxes*: ordered message queues on which a task
can park in order to receive messages.

Every running task owns one mailbox. `task.address` and `task.self` return
opaque values of type `address`, which `task.send` consumes as its destination
argument.

Thus, messages are sent to tasks via `<address> task.send`, and tasks park on
receive with a bare `task.receive` inside of the task body. Mailboxes can
receive any value type *besides* `task`, which is necessary to ensure that a
task's stack can never contain its own handle.

### External ports and processes

A *port* is a value that stands for a resource outside the runtime: a
subprocess, a listener, or a connection. A *byte endpoint* is one readable or
writable stream: a standard stream, an open file, a process pipe, or one
direction of a connection.

#### Ownership

A port is owned by the task that created it, or by the session root.
Ownership governs lifetime, not use: any code holding a port value may operate
on it, and copying, storing, or returning the value does not change the owner.

When an owner ends, its ports accept no new operations and their pending
operations are cancelled. The owner does not finish until every resource it
owns has shut down. A port value that outlives its owner remains a valid
handle to the resource's final state.

Only `@give` transfers ownership, and only code running in a port's owner may
give it. `@give` moves the ports into a child task as it creates that child,
so a port always has exactly one owner.

#### Waiting

A port operation may park the current task, or the root, until the host is
ready. Such a wait is cancelled and timed out exactly as a task wait is, and a
cancelled wait fails only the task, or the root, that was waiting. Input and
output queues are bounded: a writer that outpaces its reader waits rather than
consuming more memory.

#### Byte endpoints

Endpoints transfer exact byte lists. Text crosses them only through the `io`
words, which encode and decode UTF-8 at the boundary.

A read returns the bytes available, and `[]` at end of input and on every
later read. One read may be pending per endpoint, and a read may leave bytes
read ahead with the endpoint value. Writes from different tasks are served in
the order they began, and each call's bytes stay contiguous.

`port.close` closes an endpoint that is its own resource, such as an open file.
Such an endpoint is owned in the same way as a port. An endpoint obtained from
a port closes with that port.

The standard streams `stream.in`, `stream.out`, and `stream.err` belong to the session
rather than to a task. Every task and the root share the same three values,
nothing closes them, and `@give` does not move them. When standard input is
the program source there is no input device, and `stream.in` raises `` `io ``.

#### Filesystem

Filesystem words take a named directory root and a relative path beneath it.
The command line provides its startup working directory as `` `cwd ``. Every
operation is available on every root, subject to operating-system permissions.
The root itself enforces containment; path manipulation is pure string
computation and guarantees nothing about containment. A mutation either takes effect
atomically or leaves its destination unchanged.

#### Processes

The shipped `proc` module provides subprocess words. A process specification
carries an absolute executable path, an argument vector, an optional absolute
working directory, and the child's complete environment. It never denotes a
shell command, it never searches `PATH`, and the child inherits no host
environment variable the program did not pass.

A process port has three byte endpoints — stdin, stdout, and stderr — and one
immutable result. The two output streams are independent. Merging them,
decoding text, and framing lines are the program's business.

The result reports how the process ended: exited with a code, signaled,
stopped, or an unknown host status. A nonzero exit code is result data, not an
error. Failures to spawn, pipe, allocate, or clean up, and timeouts and
cancellation, are errors of their ordinary kinds.

Process ports are provided on POSIX hosts. Each child starts in its own
process group; when its owner ends, the group is signaled and the child reaped
before the owner finishes. Descendants that stay in the group are covered; a
child that starts a new session escapes. A host that cannot own a process
tree this way rejects process creation rather than cleaning up one PID.

#### Listeners

Listening takes one local IP literal and a port number, subject to
operating-system restrictions and runtime limits. The address is normalized
before binding and never resolved through a name service. Port number zero
requests an ephemeral one.

A listener is a port, bound and listening before its value is returned. Accept
is its only operation that parks. Its bound address and port number are
readable while it is open. A bind failure raises `` `io ``, and the error
contains the requested address, the requested port number, and one reason
from a closed vocabulary.

Closing a listener, explicitly or by its owner ending, is idempotent.
Afterwards its address is no longer readable, every pending accept fails, and
the same address and port number may be bound again.

#### Connections

Accepting yields a connection: a port owned by whoever accepted it, not by
the listener's owner. Closing the listener leaves accepted connections open. A
connection not yet accepted stays in the host's backlog; the runtime takes one
only while an accept is pending and the limit on live connections has not
been reached.

A connection's two directions are byte endpoints. Both ends' addresses are
readable while it is open. A peer failure raises `` `io ``, and the error
contains the peer's address, the peer's port number, and one reason from a
closed vocabulary.

An explicit close delivers the bytes already queued and then shuts the socket
down. An owner's end discards them and shuts down at once.

A serving word built over connections runs its handler in a fresh unit per
request, and the handler must leave exactly one result. A request's framing
failure, or its handler's failure or ill-formed result, is data to the serving
word and affects only that request. A serving word runs until it is cancelled
or accept fails fatally. Either ending quiesces its children by the ordinary
ownership rules, and it never closes a listener it did not create.

## Standard environment

[`ENVIRONMENT.md`](ENVIRONMENT.md) defines the shipped module transports,
host-backed library contracts, project and package system, command-line
interface, and source formatter.
