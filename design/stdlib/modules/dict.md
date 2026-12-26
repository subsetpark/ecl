## dict

### associate

#### Examples

```ecl
`args ["inspect" "alpha"] dict.associate
# => {args ("inspect" "alpha")}
```

### zip

#### Examples

```ecl
[a b] [1 2] dict.zip
# => {a 1 b 2}
```

### map

#### Examples

```ecl
{a 1 b 2} (swap pop 10 *) dict.map
# => {a 10 b 20}
```

### merge

#### Examples

```ecl
{a 1 b 2} {b 20 c 30} dict.merge
# => {a 1 b 20 c 30}
```

### split

#### Examples

```ecl
{a 1 b 2} [b] dict.split pair
# => ({b 2} {a 1})
```

### take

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

### at

#### Examples

```ecl
{a 1 b 2 c 3} [c a] dict.at
# => (3 1)
```

### at-or

#### Examples

```ecl
{a 1 b 2} [a z] 0 dict.at-or
# => (1 0)
```

### del

#### Examples

```ecl
{a 1 b 2 c 3} [a c] dict.del
# => {b 2}
```

### evolve

#### Examples

```ecl
{a 1 b 2} {a (10 *) b (1 +)} dict.evolve
# => {a 10 b 3}
```

### filter

#### Examples

```ecl
{a 1 b 2 c 3} (swap pop 2 >=) dict.filter
# => {b 2 c 3}
```

### from-keys

#### Examples

```ecl
[a b c] 0 dict.from-keys
# => {a 0 b 0 c 0}
```

### from-kvs

#### Examples

```ecl
[a 1 b 2] dict.from-kvs
# => {a 1 b 2}
```

### from-pairs

#### Examples

```ecl
[[a 1] [b 2]] dict.from-pairs
# => {a 1 b 2}
```

### get

#### Examples

```ecl
{a 1 b 2} `a 0 dict.get
# => 1
{a 1 b 2} `z 0 dict.get
# => 0
```

### has?

#### Examples

```ecl
{a 1 b 2} [a z] dict.has?
# => [1 0]
```

### in?

#### Examples

```ecl
[a z] {a 1 b 2} dict.in?
# => [1 0]
```

### keys

#### Examples

```ecl
{a 1 b 2} dict.keys
# => (`a `b)
```

### keys-exactly?

#### Examples

```ecl
{a 1 b 2} [b a] dict.keys-exactly?
# => 1
{a 1} [a b] dict.keys-exactly?
# => 0
```

### merge-with

#### Examples

```ecl
{a 1 b 2} {b 20 c 30} (rolldown pop +) dict.merge-with
# => {a 1 b 22 c 30}
```

### of

#### Examples

```ecl
[c a] {a 1 b 2 c 3} dict.of
# => (3 1)
```

### pairs

#### Examples

```ecl
{a 1 b 2} dict.pairs
# => ((`a 1) (`b 2))
```

### put

#### Examples

```ecl
{a 1} `b 2 dict.put
# => {a 1 b 2}
```

### reject

#### Examples

```ecl
{a 1 b 2 c 3} (swap pop 2 >) dict.reject
# => {a 1 b 2}
```

### size

#### Examples

```ecl
{a 1 b 2 c 3} dict.size
# => 3
```

### update

#### Examples

```ecl
{a 1 b 2 c 3} [a c] (10 *) dict.update
# => {a 10 b 2 c 30}
```

### update-or

#### Examples

```ecl
{a 1} `a 0 (10 +) dict.update-or
# => {a 11}
{a 1} `b 0 (10 +) dict.update-or
# => {a 1 b 0}
```

### vals

#### Examples

```ecl
{a 1 b 2} dict.vals
# => [1 2]
```
