## error

### with-message

#### Examples

```ecl
`io error.new "unavailable" error.with-message
# => {kind io msg "unavailable"}
```

### kind-in?

#### Examples

```ecl
`io error.new [io timeout] error.kind-in?
# => 1
`domain error.new [io timeout] error.kind-in?
# => 0
```

### kind?

#### Examples

```ecl
`io error.new `io error.kind?
# => 1
`io error.new `domain error.kind?
# => 0
```

### new

#### Examples

```ecl
`io error.new
# => {kind io}
```

### valid?

#### Examples

```ecl
`io error.new error.valid?
# => 1
{msg "no kind"} error.valid?
# => 0
```

### with-data

#### Examples

```ecl
`domain error.new {limit 10} error.with-data
# => {kind domain data {limit 10}}
```
