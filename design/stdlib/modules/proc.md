## proc

#### Spawn specification

| Field | Value | Required / default |
| --- | --- | --- |
| `` `executable `` | Absolute executable path string; no `PATH` lookup | Required |
| `` `args `` | List of argument strings, excluding the executable name | `[]` |
| `` `cwd `` | Absolute directory path string without `.` or `..` components | Startup working directory |
| `` `env `` | String-to-string dictionary, for example `{"LANG" "C"}` | `{}`; the child's complete environment |

#### Examples

On a POSIX host with `/bin/cat`, capture a byte-exact round trip:

```ecl
{executable "/bin/cat" stdin [104 101 108 108 111 10]} proc.run
# {term {kind exited code 0} stdout [104 101 108 108 111 10] stderr []}
```

A fuller specification adds arguments, a working directory, and environment:

```ecl
{executable "/bin/echo"
 `args ["hello world"]
 `cwd "/tmp"
 `env {"LANG" "C"}
 `stdout-limit 4096
 `stderr-limit 4096
 `timeout-ms 1000} proc.run
`stdout at chars
# "hello world\n"
```

These examples require the executables and directory they use to exist, and the
host to permit the requested paths and capture bounds. Use `bytes` to encode
text for stdin and `chars` to decode complete UTF-8 output. Arbitrary process
output may not be valid UTF-8.

### kill

#### Examples

Force-terminate a running child process group and wait for its status:

```ecl
{executable "/bin/sleep" args ("10")} proc.spawn `p set
p proc.kill
p proc.wait `kind at
p port.close
# => signaled
```

### read-stderr

#### Examples

```ecl
{executable "/bin/sh" args ("-c" "echo err >&2")} proc.spawn `p set
p 64 proc.read-stderr chars
p proc.wait pop
p port.close
# => "err\n"
```

### read-stdout

#### Examples

```ecl
{executable "/bin/cat"} proc.spawn `p set
p "hi" bytes proc.write
p proc.stdin port.finish
p 64 proc.read-stdout chars
p proc.wait pop
p port.close
# => "hi"
```

### run

#### Examples

```ecl
{executable "/bin/cat"} `stdin "hello" bytes put proc.run
`stdout at chars
# => "hello"
```

### spawn

#### Examples

```ecl
{executable "/bin/cat"} proc.spawn `p set
p "hi" bytes proc.write
p proc.stdin port.finish
p proc.stdout io.read
p proc.wait pop
p port.close
# => "hi"
```

### stderr

#### Examples

```ecl
{executable "/bin/sh" args ("-c" "echo err >&2")} proc.spawn `p set
p proc.stderr io.read
p proc.wait pop
p port.close
# => "err\n"
```

### stdin

#### Examples

```ecl
{executable "/bin/cat"} proc.spawn `p set
p proc.stdin dup "hi" io.write port.finish
p proc.stdout io.read
p proc.wait pop
p port.close
# => "hi"
```

### stdout

#### Examples

```ecl
{executable "/bin/sh" args ("-c" "echo out")} proc.spawn `p set
p proc.stdout io.read
p proc.wait pop
p port.close
# => "out\n"
```

### terminate

#### Examples

Request ordinary termination of a child process group and wait for exit:

```ecl
{executable "/bin/sleep" args ("10")} proc.spawn `p set
p proc.terminate
p proc.wait `kind at
p port.close
# => signaled
```

### wait

#### Examples

```ecl
{executable "/bin/cat"} proc.spawn `p set
p proc.stdin port.finish
p proc.wait
p port.close
# => {kind exited code 0}
```

### write

#### Examples

```ecl
{executable "/bin/cat"} proc.spawn `p set
p "hello" bytes proc.write
p proc.stdin port.finish
p 64 proc.read-stdout chars
p proc.wait pop
p port.close
# => "hello"
```
