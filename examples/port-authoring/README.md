# Author a port

[`tutorial.zig`](../../test/native/tutorial.zig) is a complete extension with a
stateful `increment` operation and a byte-stream `echo` operation. It imports
only `ecl-native`. Both operations satisfy the same `port.*` contracts as the
network and process libraries.

Build and run from the repository root:

```sh
timeout 300 zig build native-fixture < /dev/null
code=$?; echo "build_exit=$code"
timeout 300 zig build < /dev/null
code=$?; echo "runtime_build_exit=$code"
ECL_PATH="$PWD/zig-out/native-fixture" timeout 30 ./zig-out/bin/ecl examples/port-authoring/main.ecl < /dev/null
code=$?; echo "example_exit=$code"
```

The program prints:

```text
3
7
[1 2 3 4]
[]
```

The empty list marks the end of the byte stream. Another task writes the
input while the caller drains the output, so the program still makes progress
when the host reduces the transport buffers to one byte. If either side fails,
the surrounding task scope joins cleanup.

## Declare the contract once

A port spec declares `name`, a private `State` type, and the lifecycle
callbacks `init`, `open`, `cancel`, and `deinit`. `open` validates the
configuration before the resource is published. `deinit` runs once after all
controller work has been joined, including after a failed initialization.
`cancel` must interrupt any waits in your backend, because the runtime
interrupts only its own byte and message waits.

Each entry in the spec's `endpoints` declares a transport, a direction, an
owner, and documentation. The direction is from the controller's point of
view: the controller reads an `.input` endpoint and writes an `.output`
endpoint. By default an exchange owns each endpoint. Use `.owner = .resource`
for a stream that several operations share.

Each entry in `operations` contains its handler, documentation, lane, and the
names of its exchange endpoints. The default lane is `.operation`. Declare a
`Lane` enum when operations need to make progress independently. In that
case, state that the operations share needs appropriate synchronization. You
do not write operation codes or endpoint masks.

Listing the port in `module.ports` generates the operation and endpoint
bindings. Export a factory with `ecl.factory` when callers should create
top-level resources. A resource kind that exists only as a child needs no
factory. To keep a short local name with a different public ECL spelling, add
the optional `.name` to a selector declaration.

## Implement the operation

A handler receives your state and an opaque controller, and it returns
`ecl.ControllerError!void`. Use `controller.input(path)` to obtain bounded
views of the request. `controller.builder()` returns a builder that
constructs a result through ordinary `try` calls, and `result()` validates and
publishes the result. A nested `list(count)` or `dictionary(pair_count)`
combines the most recently constructed values. The host drives and bounds all
construction work whose size the user controls.

Acquire an endpoint with `try controller.endpoint(Port, .name)`. The
endpoint's type provides only the methods that suit its direction:

| Capability | Methods |
|---|---|
| Byte input | `read(buffer)` returns a positive length or `null` for EOF |
| Byte output | `write(bytes)` accepts the entire slice; `finish()` ends output |
| Message input | `receive()` returns a view or `null`; `reply()` builds a reply sender |
| Message output | `send()` publishes the builder; `forward()` publishes the received message; `finish()` ends output |

A failed write may leave a prefix of the bytes accepted, so do not retry
automatically. A message send and a result publication consume their value
only on success. When a consuming call fails, the caller keeps ownership of
the value for cleanup. The controller holds at most one received message at a
time. `discardMessage()` releases that message, and `resultMessage()` returns
it as the operation result. When the controller returns, the host cleans up
any unconsumed messages and any unfinished construction. Views and borrowed
endpoints must not be used after the controller invocation returns.

On success, `child(Port, dependency)` consumes a configuration and replaces
it with a provisional resource. On failure, the configuration is kept and the
partial startup is cleaned up. When ECL code receives the child, the child is
published into the receiving task scope. Dependent children close before
their parent's backend is destroyed.

For a scalar result, ECL code uses `port.call`. A streaming caller uses
`port.begin` and concurrent tasks. `port.await` waits for completion, and it
does not drain output. Neither completion nor finishing a direction implies
durability or an external acknowledgement, because those remain explicit
library operations.

See [the conformance examples](../PORTS.md) for transactions, broker delivery,
RPC replies, dependent buffers, and recovery after cancellation. The native
ABI is a boundary at which the host translates values, so extension authors do
not access interpreter state, allocators, scheduling, or manual advancement
APIs.
