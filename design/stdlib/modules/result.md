## result

### map

#### Examples

```ecl
[2 3] result.ok (+) result.map
# => {ok [5]}
```

### either

#### Examples

```ecl
{kind io} result.err (first) (`kind at) result.either
# => io
```

### recover-kinds

#### Examples

```ecl
{kind io} result.err [io timeout] (pop 99 wrap) result.recover-kinds
# => {ok ([99])}
```

### all

#### Examples

```ecl
({ok [1]} {ok [2]}) result.all
# => {ok ([1] [2])}
({ok [1]} {err {kind io}}) result.all
# => {err {kind io}}
```

### err

#### Examples

```ecl
`io error.new result.err
# => {err {kind io}}
```

### err?

#### Examples

```ecl
`io error.new result.err result.err?
# => 1
[1] result.ok result.err?
# => 0
```

### map-err

#### Examples

```ecl
`io error.new result.err ("retry" error.with-message) result.map-err
# => {err {kind io msg "retry"}}
```

### ok

#### Examples

```ecl
[1 2] result.ok
# => {ok [1 2]}
```

### ok?

#### Examples

```ecl
[1] result.ok result.ok?
# => 1
`io error.new result.err result.ok?
# => 0
```

### or-default

#### Examples

```ecl
[42] result.ok [0] result.or-default
# => [42]
`io error.new result.err [0] result.or-default
# => [0]
```

### or-raise

#### Examples

```ecl
[42] result.ok result.or-raise
# => [42]
```

### partition

#### Examples

```ecl
({ok [1]} {err {kind io}} {ok [2]}) result.partition pair
# => (([1] [2]) ({kind io}))
```

### recover

#### Examples

```ecl
`io error.new result.err (pop 0) result.recover
# => {ok [0]}
```
