## net

### listen

#### Examples

Bind an ephemeral port and read back the assigned address:

```ecl
{address "127.0.0.1" port 0} net.listen
dup net.local-address
swap port.shutdown
# Leaves {address "127.0.0.1" port n}, where n is the assigned port.
```

A one-connection greeting server, which blocks until a peer connects. The
first `port.shutdown` delivers the queued bytes and closes the connection, and
the second `port.shutdown` closes the listener.

```ecl
{address "127.0.0.1" port 8080} net.listen
dup net.accept
dup "hello\n" bytes net.write
port.shutdown
port.shutdown
```

### accept

#### Examples

Accept one incoming TCP connection and close both the connection and listener:

```ecl
{address "127.0.0.1" port 8080} net.listen
dup net.accept
port.shutdown
port.shutdown
```

### input

#### Examples

Read all UTF-8 text sent by a peer through the connection's input stream:

```ecl
{address "127.0.0.1" port 8080} net.listen `l set
l net.accept `c set
c net.input io.read
c port.shutdown
l port.shutdown
```

### local-address

#### Examples

```ecl
{address "127.0.0.1" port 0} net.listen
dup net.local-address `address at
swap port.shutdown
# => "127.0.0.1"
```

### output

#### Examples

Write a response and send TCP half-close while keeping the input side open:

```ecl
{address "127.0.0.1" port 8080} net.listen `l set
l net.accept `c set
c net.output dup "ok\n" io.write port.finish
c port.shutdown
l port.shutdown
```

### peer-address

#### Examples

Inspect the connected peer's `{address string port int}` dictionary:

```ecl
{address "127.0.0.1" port 8080} net.listen `l set
l net.accept dup net.peer-address swap port.shutdown
l port.shutdown
```

### read

#### Examples

Read up to 1024 raw bytes from an accepted connection:

```ecl
{address "127.0.0.1" port 8080} net.listen `l set
l net.accept `c set
c 1024 net.read
c port.shutdown
l port.shutdown
```

### write

#### Examples

Queue raw UTF-8 bytes on an accepted connection:

```ecl
{address "127.0.0.1" port 8080} net.listen `l set
l net.accept `c set
c "hello\n" bytes net.write
c port.shutdown
l port.shutdown
```
