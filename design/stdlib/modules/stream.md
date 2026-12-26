## stream


### err

#### Examples

```ecl
stream.err "error\n" bytes stream.write
# Writes "error\n" to stderr.
```

### in

#### Examples

Read all available bytes from standard input:

```ecl
stream.in stream.read-all
# Leaves all bytes read from stdin.
```

### out

#### Examples

```ecl
stream.out "hello\n" bytes stream.write
# Writes "hello\n" to stdout.
```

### read

#### Examples

```ecl
`cwd "notes.txt" fs.open-reader `r set
r 16 stream.read
r port.close
# Leaves at most 16 bytes from notes.txt.
```

### read-all

#### Examples

```ecl
`cwd "notes.txt" fs.open-reader `r set
r stream.read-all
r port.close
# Leaves every byte of notes.txt.
```

### read-line

#### Examples

```ecl
`cwd "notes.txt" fs.open-reader `r set
r stream.read-line chars
r port.close
# Leaves the first line of notes.txt, including its trailing newline.
```

### write

#### Examples

Write a byte list, or a list of byte lists contiguously without joining them:

```ecl
stream.out "hello " bytes "world\n" bytes pair stream.write
# Writes "hello world\n" to stdout.
```
