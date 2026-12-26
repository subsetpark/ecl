## path


### absolute?

#### Examples

```ecl
"/a/b" path.absolute?
# => 1
"a/b" path.absolute?
# => 0
```

### basename

#### Examples

```ecl
"/a/b/c.ecl" path.basename
# => "c.ecl"
"/a/b/" path.basename
# => "b"
```

### components

#### Examples

```ecl
"/a/b/c" path.components
# => ("a" "b" "c")
"a/../b" path.components
# => ("b")
```

### dirname

#### Examples

```ecl
"/a/b/c.ecl" path.dirname
# => "/a/b"
"file.ecl" path.dirname
# => "."
```

### extension

#### Examples

```ecl
"x/y.tar.gz" path.extension
# => ".gz"
"README" path.extension
# => ""
```

### join

#### Examples

```ecl
["a" "b" "c.ecl"] path.join
# => "a/b/c.ecl"
["/a" "../b"] path.join
# => "/b"
```

### normalize

#### Examples

```ecl
"a/./b/../c//d" path.normalize
# => "a/c/d"
"/../a/b" path.normalize
# => "/a/b"
```

### relative?

#### Examples

```ecl
"a/b" path.relative?
# => 1
"/a/b" path.relative?
# => 0
```

### valid-relative?

#### Examples

```ecl
"a/b.txt" path.valid-relative?
# => 1
"../a" path.valid-relative?
# => 0
```
