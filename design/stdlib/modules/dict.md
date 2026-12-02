## dict

### associate

#### Examples

```ecl
`args ["inspect" "alpha"] dict.associate
# => {args ["inspect" "alpha"]}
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
