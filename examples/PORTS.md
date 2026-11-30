# Common ports

`net`, `proc`, and ABI v5 extensions use the same port capabilities and the
same controller lifecycle. Libraries provide factories, operations, and
endpoint selectors as ordinary module bindings. The runtime is responsible for
admission, publication into task scopes, completion of cancellation, transport
backpressure, and joining cleanup. The network and process
adapters call their typed backends directly. Extension adapters instead
translate the SDK's opaque views and builders at the ABI boundary.

Use `port.call` for an operation whose result needs no additional streaming.
For streams, use `port.begin`, obtain the declared endpoints with
`port.endpoint`, and run the input side and each independent output consumer
concurrently. `port.await` waits for completion, and `port.result`
claims the one result. Neither word drains output. `port.finish` ends one
direction, `port.shutdown` invokes a registered graceful shutdown, and
`port.close` aborts the resource or exchange and joins its cleanup.

Retaining or sending a capability shares the use that the capability
permits, and it does not move ownership. `@give` transfers ownership of
resources and exchanges, but an endpoint remains a borrowed use of its
source. A new child
resource contained in a result or a message stays provisional until a receive
or claim takes it atomically. A child's dependency on its parent survives a
transfer between task scopes. An accepted TCP connection does not depend on
its listener.

The observable contracts and limits are in [STDLIB.md](../design/STDLIB.md#port).
Native loading and SDK ownership contracts are in
[ENVIRONMENT.md](../design/ENVIRONMENT.md#native-modules).

## Authoring a port

The [authoring tutorial](port-authoring/README.md) contains a complete small
Zig extension, and ECL clients for a scalar result and for a concurrent byte
stream. The extension's declarations generate the selector bindings that both
clients use.

## Executable examples

These examples use the deterministic [ABI v5 fixture](../test/native/ports.zig).
Each directory includes build instructions and an exact output transcript.

- [Storage](port-storage/README.md): structured rows, exclusive transactions,
  cursor positioning, and separate durability acknowledgement.
- [RPC](port-rpc/README.md): backend requests with opaque reply endpoints,
  interleaved notifications, and replies delivered out of order.
- [Broker](port-broker/README.md): delivery capabilities, one-time
  acknowledgement, and explicit redelivery.
- [Device](port-device/README.md): dependent buffer handles, deferred backend
  work, and cancellation that joins that work.
- [Multiplexing](port-multiplex/README.md): independent child channels and
  parent failure propagation.

These fixtures demonstrate protocols. They are not production integrations
with a database, a network broker, a GUI, or an accelerator.

## Conformance evidence

The public ECL tests in [native_test.zig](../src/tests/native_test.zig) exercise
all eight interaction families. The primary scenarios below are supplemented
in that file by ownership, cancellation, publication failure, queue pressure,
competing claims, retained identities, and cleanup tests.

| Family | Primary public ECL test (after the `native:` prefix) |
|---|---|
| Process/media | `media pipeline drains output and diagnostics concurrently under pressure` |
| Database/storage | `storage transactions are exclusive and commit does not imply durability` |
| Datagram | `datagrams preserve empty payload metadata and explicit loss events` |
| Serial/file watcher | `watcher configuration progresses independently of a subscription and disconnect` |
| Multiplexed connection | `multiplexed channels preserve boundaries and independent progress under pressure` |
| Broker consumer | `broker delivery messages carry one-time acknowledgement capabilities` |
| Bidirectional RPC | `bidirectional RPC interleaves notifications and correlates out of order replies` |
| Native object/accelerator | `device closure joins backend work on transferred buffer children` |

The fixture runners exercise one and eight workers with tiny transport
capacities. [Process tests](../src/tests/process_test.zig) and
[network tests](../src/tests/net_test.zig) exercise the corresponding first-party
compositions, including concurrent bounded capture and provisional accepted
connections. [Initialized-Session OOM probes](../src/tests/oom_test.zig) cover
allocation failure at publication and transport boundaries.

Run `zig build test-ports` for these behavior families and `zig build precommit`
for the source-change gate, with closed stdin and bounded timeouts. Scheduler
lifetime changes also require the Linux/Docker TSan procedure in the
[testing guide](../agent-guides/testing.md#tsan).
