{:title "Dealing With the Stack"
 :prefix ["docs"]
 :slug "dealing-with-the-stack"}

%%%

Here is a "stack-native" way to calculate the intersection of two arrays:

```ecl
(x y -- i)
(over has? where at) `inter def
```

We can step through it:

1. `over` copies `x` to the top of the stack. Its shape is `(x y -- x y x)`.
2. `has?` returns a mask over `y`, where `1` corresponds to every value that's
   also in `x`. It consumes `y x`: the `y` that we started with and the `x`
   that was copied in step 1.
3. `where` converts that big mask into a list of indices.
4. `at` uses the list of indices to index into the original `x`.

The entire program is a single function-composion chain; every word is applied
to the stack left by the word before it. Steps 2—4 are an efficient and
idiomatic---in the idiom of array programming---way to say "every element of `x`
that's in `y`."

But while the program lacks any elaborate application patterns, it's hard to
say that its straight-line *application structure* translates to a straight
*dataflow* line. Step one consists of a stack-shuffling operation: the
manipulation of the values of the operand stack, not through computation of
values, but by swapping their order, duplicating them, or removing them, in
order to get them into the "right shape" that's expected by the later elements
of the program.

This is, for many, an unintuitive, fiddly, and clumsy thing to have to think
about. The words `has? where at` require both that the stack be shaped a
certain way before they run, and that the stack be shaped a certain way *as*
they run; the programmer must then reason backwards from those requirements to
the set of operations that go from the unmanipulated program arguments to the
required shape. In this case, the actual acrobatics required are modest—a
single shuffling word—but the type of reasoning required to arrive at them
might reasonably be considered awkward, error-prone, and rather beside the
point of the program itself.

There is thus a tension inherent in any stack language, like ECL: the basic
syntax and semantics of the language mean that function composition and
pointfree application are essentially the *natural* style; at the same time,
the raw material that enables those surface qualities can itself be unpleasant
to deal with directly.

ECL offers two supplementary approaches to compensate for this unpleasantness:
combinators and locals. Neither one is a zero-cost abstraction: manipulating
values on the stack directly, so that they're in the right shape, is the most
direct and efficient way to write a program. But they will very often result in
a program which is easier to read, easier to think through, and easier to
modify. 

## Combinators

```ECL
(x y -- i)
((pop id) (in? where) bi at) `inter def
```

Here we see a synonymous program, albeit both longer and less efficient. `bi`
applies two quotations to the same view of the stack and leaves both of their
results in order on the top of the stack. Those two results are then consumed
by `at`.

The program, while wordier than the direct solution, has an arguably
simpler overall shape: the two initial arguments are passed through two
separate functions, and the results are then combined into a single value.

## Locals

```ECL
(x y -- i)
(.x .x .y in? where at) `inter def
```

If the direct approach and the combinator approach form a spectrum between
efficiency and elegance, then locals arguably land somewhere in the middle. The
programmer is still asked to reason independently about stack shape---the logical
shape of "take a mask on `x` with respect to `y` and apply it to `x`", `f(x,y)
|> x` has to be inverted spatially, such that the mask-taking is bounded on
either side by `x` and `where`. On the other hand, having arrived at the stack
shape we need, we can *declare* it by simply placing the tokens representing
the arguments in their proper position, rather than *reasoning* through the
primitive moves required to go from one shape to another.

Variables in stack languages have often gotten a bit of a bad rap. It's
partially because the combinatory idiom to which concatenative languages
aspire was expressly designed to eliminate the need for them. It's also
because, when they are lexically scoped, they break the concatenative nature of
the language. A program in which `x` is bound can't be replaced, abstracted, or
moved without changing its meaning depending on the boundness of `x` in its new
lexical context.

While this latter point is technically true of locals in ECL, its blast radius
is significantly reduced, as local variables are not lexically scoped: some
quotation `(|x| ... ( ... ))` does not bind `x` in its nested quotation.

# Interlude: measured application and `inter-len`

The set-intersection example occurred to me during the exercise of writing out
a program to calculate the Jaccard similarity of two arrays---`|x∩y| ÷ |x∪y|`.
We can write a program:

```ecl
### def inter
((pop id) (in? where) bi at) `inter def

### def union
(cat distinct) `union def

### def jaccard
((inter) (union) bi (len) both /) `jaccard def
```

First I want to elaborate on the behaviour of `bi`. The Factor word `bi` is
unary: it grabs an element from the top of the stack, and passes it as an
agument to two different quotations. It would thus be unsuitable for
application in `inter`, which needs two values. In Factor we'd reach for `2bi`,
which, as its name implies, consumes two values, not one.

ECL doesn't have separate-arity versions of its important combinators. Instead,
the combinators execute under so-called *measured application*, which
dynamically measures the lowest consumed element of the stack by any of their
quotations, and uses that to decide how many elements should be consumed after
the combinator is finished. This allows us to apply quotations of arbitrary
arity with the same word.

This example also demonstrates one of the knock-on effects of this choice:
because `bi` doesn't have a fixed arity, we need to infer which values are
"returned" by each application. In the case of the left application in `inter`,
which wants to "select" `x` from `x` and `y`, simply popping `y` off the stack
isn't enough. We need to "touch" the intended value with `id`, which would
otherwise be a no-op. 

The Jaccard example is also a good one to demonstrate ECL's array semantics. In
this case we're not actually interested in the intersection or sum; we're only
interested in the numbers of their elements. We can thus write a new version of
the program:

```ecl
### def inter-len
(in? sum) `inter-len def

### def union-len
((pop len) (len) (inter-len) tri - +) `union-len def

### def jaccard
([inter-len] [union-len] bi /) `jaccard def
```

I note in passing that we can define the size of a union in terms of the size
of the intersection. I want to draw attention to `inter-len`, which has dropped
to just two words: `in? sum`. The conforming semantics of `in?` mean that "mark
the elements of `x` that are in `y`" is a single vectorized operation,
resulting in a bitmask; we can then sum the 1s in the mask. Thus we avoid not
only iterating over each element of `x`, but also constructing the intersection
array if all we need is its cardinality.

# When to stack-shuffle

Let's look again at our version with `bi`:

```ECL
(x y -- i)
((pop id) (in? where) bi at) `inter def
```

In the first quotation, we *still* perform some shuffling: it's passed 
`x y`, and we want to return `x` alone; so we `pop` `y` and then apply `id` to
`x` in order to "select" it. 

The question then arises: why is that easier to reason about than the use of
`over` in the original example? I take for granted that it is, at least for me,
and that there are some programmers who are like me in this respect.

There are a couple credible reasons that this might be so: for one, removing a
value is arguably simpler than copying a value over its neighbor. It results in
a net reduction between before and after, and less is simpler than more
(removing the top element of the stack is arguably the simplest shuffling
operation you could perform). So we might start with the operation types
themselves.

Let's sketch out an informal formalization of stack-shuffling words. We might
say, for instance, that there are three core edit operations possible on a
stack of values:

- `DELETE`
- `DUPLICATE`
- `MOVE`

And each operation is parameterized by some `n` representing the stack depth at
which it operates. 

Then we might start by claiming that deletion is simpler than duplication, and
duplication is simpler than moving. We might also claim that operations at
shallow depths are easier to think about than operations at deeper depths; that
is, `DELETE(0)` (remove the top element, or `pop`), is strictly simpler than
`DELETE(1)` (remove the 1-from-top element, or `nip`). `MOVE` requires a second
parameter: the number of spaces to move the element up or down. That in itself
is good reason to consider it the most complex of the three primitive
operations, and we might also claim that `MOVE` complexity further scales with
its second parameter, that is, the farther away an element lands, the harder
that operation is to model in the mind. Finally (maybe trivially) we can claim
that any word that decomposes into multiple operations is more complex than a
word which decomposes into a single operation.

All well and good. But I think we should also claim that the use of combinators
dramatically improves the ease of reasoning around stack words because it can
provide *hard bounds* to their effects. In an invocation like `bi`:

```ECL
x y z q p bi
```

We have a strong guarantee that the resulting stack will look like this:

```
... <q-effects> <p-effects>
```

That is, if `q` contains a stack shuffling word, it's guaranteed to be
bounded in the result stack by the remainder stack and the effects of `p`.[^1]
I think it's just as important that the results of `q` and `p` are,
respectively, placed in the same visual relationship as `q` and `p` themselves.
We can probably say that in *any* combinator, if any elements of the result can
be placed in bijection with any elements of the predecessor, then the
combinator should ensure that the spatial relationship among the predecessor
elements is mirrored by the spatial relationship among the successor elements.

[^1]: In fact, in languages like Factor, where `bi` has a fixed arity, the
    resulting picture is even clearer. It's guaranteed to be 

    ```
    x y <q-effects> <p-effects>
    ```

So there's also a 2-fold hierarchy of shapes here. If the shape of `dup` is 
`( x -- x x )`, then the shape of `bi` is `*( ..x q p -- q(x) p(x) )`, to hastily mint
some new notation. The shape of `bracket` is `*( ..x ..y q p -- q(x) p(y))`.
And so on. In these cases the elements of our universe are not stack elements
but contiguous stack *regions*.

And of course there's an obvious parallel between stack regions and the
inputs and (multi-arity) outputs of functions. We grasp intuitively that a
contiguous width-2 region of the stack maps to the two arguments of a binary
function like `+`. We can grasp intuitively (far more intuitively than in a
conventional applicative language) that a word may have multiple outputs,
too, and that those outputs are guaranteed to be similarly contiguous after the
word is evaluated. Finally, stack regions have much stronger static ordering
guarantees than stack elements. An element on the stack is always subject to be
deleted, duplicated, or moved out from under us. But regions can only be
emitted and consumed. Our language entirely lacks the vocabulary or syntax to
move, duplicate or delete `<q-effects>`.

This may well be what we mean when we talk about "dataflow". Combinators allow
us to tightly circumscribe the universe within which any particular
stack-shuffling word may have an effect, and allow us to abstract upwards from
the algebra consisting of `Element` with the operations `DELETE`, `DUPLICATE`,
`MOVED` to that consisting of `Region` with the operations `EMIT`, `CONSUME`.
