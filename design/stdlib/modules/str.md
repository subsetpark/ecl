## str

### contains?

#### Examples

```ecl
"hello" "ell" str.contains?
# => 1
```

### format

#### Examples

```ecl
["Ada" 2] "name={} n={}" str.format
# => "name=Ada n=2"
```

### replace

#### Examples

```ecl
"a-b-c" "-" "+" str.replace
# => "a+b+c"
```

### split

#### Examples

```ecl
"a,b,c" "," str.split
# => ("a" "b" "c")
```

### trim

#### Examples

```ecl
"  hello  " str.trim
# => "hello"
```

### upper

#### Examples

```ecl
"Hello, wörld!" str.upper
# => "HELLO, WöRLD!"
```

### ends?

#### Examples

```ecl
"main.ecl" ".ecl" str.ends?
# => 1
"main.ecl" ".zig" str.ends?
# => 0
```

### index-of

#### Examples

```ecl
"banana" "na" str.index-of
# => 2
"banana" "xy" str.index-of
# => 6
```

### join

#### Examples

```ecl
["a" "b" "c"] "-" str.join
# => "a-b-c"
```

### lower

#### Examples

```ecl
"Hello, Wörld!" str.lower
# => "hello, wörld!"
```

### pad-left

#### Examples

```ecl
"42" 5 \0 str.pad-left
# => "00042"
```

### pad-right

#### Examples

```ecl
"hi" 5 \. str.pad-right
# => "hi..."
```

### repeat

#### Examples

```ecl
"ab" 3 str.repeat
# => "ababab"
```

### starts?

#### Examples

```ecl
"hello" "he" str.starts?
# => 1
"hello" "lo" str.starts?
# => 0
```

### str?

#### Examples

```ecl
"abc" str.str?
# => 1
[97 98 99] str.str?
# => 0
```

### trim-left

#### Examples

```ecl
"  hello  " str.trim-left
# => "hello  "
```

### trim-right

#### Examples

```ecl
"  hello  " str.trim-right
# => "  hello"
```
