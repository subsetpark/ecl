# Multiplexed child channels

This deterministic ABI v5 fixture models independent message channels on one
connection. Each channel is an opaque dependent resource with its own operation
lane. When one channel's output is full, its sibling channels can still make
progress. After a channel exchange is cancelled and its controller
acknowledges the cancellation, another exchange can run on the same
channel.

From the repository root:

```sh
timeout 300 zig build native-fixture < /dev/null
timeout 300 zig build < /dev/null
ECL_PATH="$PWD/zig-out/native-fixture" timeout 30 ./zig-out/bin/ecl examples/port-multiplex/main.ecl < /dev/null
```

Expected output:

```text
{'channel 1 'payload ()}
'io
9
'cancelled
```

The disconnect operation accepts its final diagnostic, and then it reports a
resource failure. That exchange keeps its buffered diagnostic and its terminal
error. The connection interrupts its dependent channels, including channels
that were transferred to other task scopes. Closing the connection joins the
cleanup of every channel. A channel value that a program keeps remains an
opaque port, and operations on it fail after the channel is closed.

The [native SDK fixture](../../test/native/ports.zig) models the protocol
without network access. It does not call into the interpreter, and it does not
implement automatic reconnection.
