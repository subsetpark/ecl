## io


### debug

#### Examples

```ecl
42 "n" io.debug
# Prints: n: 42
# => 42
```

### eprint

#### Examples

```ecl
"warning: retrying" io.eprint
# Writes "warning: retrying\n" to stderr.
```

### inspect

#### Examples

```ecl
[1 2 3] io.inspect
# Prints: [1 2 3]
# => [1 2 3]
```

### lines

#### Examples

```ecl
`cwd "notes.txt" fs.open-reader dup io.lines swap port.close
# Leaves the lines of notes.txt as a list of strings.
```

### pp

#### Examples

```ecl
{a 1 b 2} io.pp
# Prints: {a 1 b 2}
```

### prin

#### Examples

```ecl
"a" io.prin "b" io.prin
# Writes "ab" to stdout with no trailing newline.
```

### print

#### Examples

```ecl
"hello" io.print
# Writes "hello\n" to stdout.
```

### read

#### Examples

```ecl
`cwd "notes.txt" fs.open-reader dup io.read swap port.close
# Leaves the full UTF-8 contents of notes.txt.
```

### read-line

#### Examples

```ecl
`cwd "notes.txt" fs.open-reader dup io.read-line swap port.close
# Leaves the first line of notes.txt, including its trailing newline.
```

### stack

#### Examples

```ecl
10 20 io.stack
# Prints:
# [0] 10
# [1] 20
# => 10 20
```

### stdin

#### Examples

Read all of standard input as a UTF-8 string:

```ecl
io.stdin
# Leaves the full contents of stdin.
```

### write

#### Examples

```ecl
stream.out "hello" io.write
# Writes "hello" to stdout without adding a newline.
```

### write-line

#### Examples

```ecl
stream.out "hello" io.write-line
# Writes "hello\n" to stdout.
```
