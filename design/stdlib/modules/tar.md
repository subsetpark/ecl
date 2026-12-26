## tar


### read

#### Examples

Inspect the validated members of a tar archive without writing to disk:

```ecl
`cwd "archive.tar" fs.read-bytes tar.read
# Leaves ({path "hello.txt" kind file bytes [104 101 108 108 111 10]} ...).
```

### unpack

#### Examples

Unpack a tar archive atomically into an absent directory and return the
extracted regular file paths:

```ecl
`cwd "unpacked" `cwd "archive.tar" fs.read-bytes tar.unpack
# Leaves ("hello.txt" ...).
```
