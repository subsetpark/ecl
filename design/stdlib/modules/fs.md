## fs


### child-dir

#### Examples

```ecl
`cwd "src" fs.child-dir `src set
src "." fs.list
# Leaves the sorted directory entries of src/.
src port.close
```

### commit-dir

#### Examples

Stage files in a private sibling directory and publish the directory atomically:

```ecl
`cwd "build" fs.stage-dir `stage set
stage "index.html" "<h1>Hello</h1>" fs.create-text
stage fs.commit-dir
```

### commit-file

#### Examples

Stream chunks into a staged writer and publish the file atomically:

```ecl
`cwd "out.txt" fs.open-writer `w set
w "hello " bytes fs.write-chunk
w "world\n" bytes fs.write-chunk
w fs.commit-file
```

### copy

#### Examples

Copy a regular file to an absent destination:

```ecl
`cwd "a.txt" `cwd "b.txt" fs.copy
```

### create-bytes

#### Examples

```ecl
`cwd "data.bin" [1 2 3] fs.create-bytes
```

### create-text

#### Examples

```ecl
`cwd "hello.txt" "hello\n" fs.create-text
```

### exists?

#### Examples

```ecl
`cwd "README.md" fs.exists?
# => 1
`cwd "missing.txt" fs.exists?
# => 0
```

### list

#### Examples

```ecl
`cwd "." fs.list
# Leaves a sorted list of {name string kind symbol} entries.
```

### lock

#### Examples

Acquire an exclusive advisory lock and release it with `port.close`:

```ecl
`cwd "app.lock" fs.lock
# Perform coordinated work while the lock is held.
port.close
```

### lstat

#### Examples

Describe an entry without following a final symlink:

```ecl
`cwd "README.md" fs.lstat
# Leaves {kind file size n}.
```

### mkdir

#### Examples

Create one absent directory beneath an existing parent:

```ecl
`cwd "output" fs.mkdir
```

### mkdirs

#### Examples

Create every missing directory along a relative path:

```ecl
`cwd "output/a/b" fs.mkdirs
```

### next-entry

#### Examples

Read entries one at a time from a directory cursor until `{}`:

```ecl
`cwd "." fs.open-list `cur set
cur fs.next-entry
cur port.close
# Leaves {name string kind symbol}, or {} when empty.
```

### open-dir

#### Examples

```ecl
host.cwd fs.open-dir `root set
root "README.md" fs.exists?
root port.close
# => 1
```

### open-list

#### Examples

```ecl
`cwd "." fs.open-list `cur set
cur fs.next-entry
cur port.close
# Leaves the first {name string kind symbol} entry, or {}.
```

### open-reader

#### Examples

```ecl
`cwd "README.md" fs.open-reader `r set
r io.read-line
r port.close
# Leaves the first line of README.md, including its newline.
```

### open-writer

#### Examples

```ecl
`cwd "out.txt" fs.open-writer `w set
w "hello\n" bytes fs.write-chunk
w fs.commit-file
```

### publish-bytes

#### Examples

Create or atomically replace a regular file with exact bytes:

```ecl
`cwd "state.bin" [1 2 3] fs.publish-bytes
```

### publish-text

#### Examples

Create or atomically replace a regular file with UTF-8 text:

```ecl
`cwd "state.txt" "ready\n" fs.publish-text
```

### read-bytes

#### Examples

```ecl
`cwd "data.bin" fs.read-bytes
# Leaves the file's bytes as a list of integers in 0...255.
```

### read-text

#### Examples

```ecl
`cwd "hello.txt" fs.read-text
# Leaves the file's UTF-8 contents as a string.
```

### remove-dir

#### Examples

Remove an empty directory:

```ecl
`cwd "empty-dir" fs.remove-dir
```

### remove-file

#### Examples

Remove a regular file or symlink:

```ecl
`cwd "temp.txt" fs.remove-file
```

### remove-tree

#### Examples

Remove a directory and all of its contents:

```ecl
`cwd "output" fs.remove-tree
```

### rename

#### Examples

Rename an entry within the same root without overwriting an existing target:

```ecl
`cwd "old.txt" "new.txt" fs.rename
```

### replace-bytes

#### Examples

Atomically replace an existing regular file with exact bytes:

```ecl
`cwd "data.bin" [4 5 6] fs.replace-bytes
```

### replace-text

#### Examples

Atomically replace an existing regular file with UTF-8 text:

```ecl
`cwd "hello.txt" "updated\n" fs.replace-text
```

### stage-dir

#### Examples

```ecl
`cwd "release" fs.stage-dir `stage set
stage "manifest.txt" "v1\n" fs.create-text
stage fs.commit-dir
```

### stat

#### Examples

Follow a final symlink within the root and describe the target:

```ecl
`cwd "README.md" fs.stat
# Leaves {kind file size n}.
```

### write-chunk

#### Examples

```ecl
`cwd "out.txt" fs.open-writer `w set
w "part 1\n" bytes fs.write-chunk
w "part 2\n" bytes fs.write-chunk
w fs.commit-file
```
